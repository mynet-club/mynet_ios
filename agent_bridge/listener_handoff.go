package main

import (
	"context"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"syscall"
	"time"

	"github.com/mynet-club/mynet_agent/mynetd"
	"github.com/mynet-club/mynet_agent/mynetd/localapi"
)

// The Unix socket is private to the entitled App Group. Only the foreground
// app accepts handoff requests. The extension initiates both directions.
const handoffTimeout = 900 * time.Millisecond

func handoffPath(home string) string { return filepath.Join(home, "api.sock") }

func expect(c *net.UnixConn, b byte) error {
	var p [1]byte
	if _, err := io.ReadFull(c, p[:]); err != nil {
		return err
	}
	if p[0] != b {
		return fmt.Errorf("unexpected listener handoff phase")
	}
	return nil
}

// One kernel accept queue survives the transfer. Before 'R' the sender
// retains ownership on any failure. After 'R' it must never resume accepting.
func sendListener(c *net.UnixConn, api *localapi.Server, release func()) error {
	f, err := api.ListenerFile()
	if err != nil {
		return err
	}
	defer f.Close()
	if _, _, err = c.WriteMsgUnix([]byte{'L'}, syscall.UnixRights(int(f.Fd())), nil); err != nil {
		return err
	}
	if err = expect(c, 'R'); err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 250*time.Millisecond)
	defer cancel()
	_ = api.Drain(ctx)
	release()
	_, err = c.Write([]byte{'G'})
	return err
}

func receiveListener(c *net.UnixConn, addr string) (*net.TCPListener, error) {
	var b [1]byte
	rights := make([]byte, syscall.CmsgSpace(4))
	n, o, flags, _, err := c.ReadMsgUnix(b[:], rights)
	if err != nil {
		return nil, err
	}
	msgs, err := syscall.ParseSocketControlMessage(rights[:o])
	if err != nil {
		return nil, err
	}
	var files []*os.File
	defer func() {
		for _, f := range files {
			_ = f.Close()
		}
	}()
	for i := range msgs {
		fds, e := syscall.ParseUnixRights(&msgs[i])
		if e != nil {
			return nil, e
		}
		for _, fd := range fds {
			syscall.CloseOnExec(fd)
			files = append(files, os.NewFile(uintptr(fd), "localapi"))
		}
	}
	if n != 1 || b[0] != 'L' || flags&syscall.MSG_CTRUNC != 0 || len(files) != 1 {
		return nil, fmt.Errorf("invalid listener message")
	}
	ln, err := net.FileListener(files[0])
	if err != nil {
		return nil, err
	}
	tcp, ok := ln.(*net.TCPListener)
	if !ok || ln.Addr().String() != addr || !tcp.Addr().(*net.TCPAddr).IP.IsLoopback() {
		_ = ln.Close()
		return nil, fmt.Errorf("unexpected local API address")
	}
	if _, err = c.Write([]byte{'R'}); err == nil {
		err = expect(c, 'G')
	}
	if err != nil {
		_ = tcp.Close()
		return nil, err
	}
	return tcp, nil
}

func dialHandoff(home string, op byte) (*net.UnixConn, error) {
	conn, err := net.DialTimeout("unix", handoffPath(home), 150*time.Millisecond)
	if err != nil {
		return nil, err
	}
	c := conn.(*net.UnixConn)
	_ = c.SetDeadline(time.Now().Add(handoffTimeout))
	if _, err = c.Write([]byte{op}); err != nil {
		_ = c.Close()
		return nil, err
	}
	return c, nil
}

func (a *mobileAgent) openHandoff() bool {
	path := handoffPath(a.homeDir)
	if st, err := os.Lstat(path); err == nil && st.Mode()&os.ModeSocket != 0 {
		_ = os.Remove(path)
	}
	ln, err := net.ListenUnix("unix", &net.UnixAddr{Name: path, Net: "unix"})
	if err != nil {
		return false
	}
	if os.Chmod(path, 0600) != nil {
		_ = ln.Close()
		return false
	}
	return a.tasks.Go(func(ctx context.Context) {
		defer ln.Close()
		stop := context.AfterFunc(ctx, func() { _ = ln.Close() })
		defer stop()
		for {
			c, err := ln.AcceptUnix()
			if err != nil {
				return
			}
			_ = c.SetDeadline(time.Now().Add(handoffTimeout))
			a.handleHandoff(c)
			_ = c.Close()
		}
	})
}

func (a *mobileAgent) handleHandoff(c *net.UnixConn) {
	var b [1]byte
	if _, err := io.ReadFull(c, b[:]); err != nil {
		return
	}
	a.apiMu.Lock()
	defer a.apiMu.Unlock()
	a.mu.Lock()
	ready := a.started && !a.background
	home := a.homeDir
	a.mu.Unlock()
	if !ready {
		return
	}
	held, err := tunnelOwnsControl(home)
	if err != nil || !held {
		return
	}
	switch b[0] {
	case 'T':
		if a.api != nil {
			_ = sendListener(c, a.api, func() { a.api = nil })
		}
	case 'B':
		if a.api == nil {
			a.adoptListener(c)
		}
	}
}

// Called under apiMu. If IPC fails the ordinary lease-aware bind path remains.
func (a *mobileAgent) adoptListener(c *net.UnixConn) {
	ln, err := receiveListener(c, mynetd.DefaultLocalAPI)
	if err != nil {
		return
	}
	api := a.newLocalAPIServer()
	if err := api.ServeListener(ln); err != nil {
		_ = ln.Close()
		return
	}
	a.api = api
}
