package main

import (
	"context"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/mynet-club/mynet_agent/mynetd/localapi"
)

func handoffTestUnixPair(t *testing.T) (*net.UnixConn, *net.UnixConn) {
	t.Helper()
	fds, err := unix.Socketpair(unix.AF_UNIX, unix.SOCK_STREAM, 0)
	if err != nil {
		t.Fatal(err)
	}
	files := []*os.File{os.NewFile(uintptr(fds[0]), "handoff-test-left"), os.NewFile(uintptr(fds[1]), "handoff-test-right")}
	conns := make([]*net.UnixConn, 2)
	for i, file := range files {
		conn, err := net.FileConn(file)
		_ = file.Close()
		if err != nil {
			t.Fatal(err)
		}
		var ok bool
		conns[i], ok = conn.(*net.UnixConn)
		if !ok {
			_ = conn.Close()
			t.Fatalf("socketpair endpoint %d is %T, want *net.UnixConn", i, conn)
		}
	}
	return conns[0], conns[1]
}

func handoffTestServer(t *testing.T, addr string) *localapi.Server {
	t.Helper()
	api := localapi.NewServer(localapi.Config{Listen: addr})
	if err := api.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = api.Close() })
	return api
}

func handoffTestStatus(t *testing.T, addr string) error {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 1500*time.Millisecond)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, "http://"+addr+"/api/v1/status", nil)
	if err != nil {
		return err
	}
	transport := &http.Transport{DisableKeepAlives: true}
	defer transport.CloseIdleConnections()
	resp, err := (&http.Client{Transport: transport}).Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("status endpoint returned HTTP %d", resp.StatusCode)
	}
	n, err := io.Copy(io.Discard, resp.Body)
	if err != nil {
		return fmt.Errorf("read status response: %w", err)
	}
	if n == 0 {
		return fmt.Errorf("empty status response")
	}
	return nil
}

func handoffTestTransfer(t *testing.T, from *localapi.Server) *localapi.Server {
	t.Helper()
	left, right := handoffTestUnixPair(t)
	defer left.Close()
	defer right.Close()
	deadline := time.Now().Add(handoffTimeout)
	_ = left.SetDeadline(deadline)
	_ = right.SetDeadline(deadline)

	var released atomic.Bool
	done := make(chan error, 1)
	go func() {
		done <- sendListener(left, from, func() { released.Store(true) })
	}()
	ln, err := receiveListener(right, from.Addr())
	if err != nil {
		t.Fatalf("receive listener: %v", err)
	}
	to := localapi.NewServer(localapi.Config{Listen: from.Addr()})
	if err := to.ServeListener(ln); err != nil {
		_ = ln.Close()
		t.Fatalf("serve received listener: %v", err)
	}
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("send listener: %v", err)
		}
	case <-time.After(handoffTimeout):
		t.Fatal("sender did not finish after receiver acknowledgement")
	}
	if !released.Load() {
		t.Fatal("sender retained listener after receiver acknowledgement")
	}
	t.Cleanup(func() { _ = to.Close() })
	return to
}

func TestListenerHandoffBidirectionalKeepsTCPAndHTTP(t *testing.T) {
	api := handoffTestServer(t, "127.0.0.1:0")
	addr := api.Addr()
	if err := handoffTestStatus(t, addr); err != nil {
		t.Fatal(err)
	}

	var attempts, successes, failures atomic.Int64
	stop := make(chan struct{})
	probeDone := make(chan struct{})
	var stopOnce sync.Once
	stopProbe := func() { stopOnce.Do(func() { close(stop) }) }
	defer func() { stopProbe(); <-probeDone }()
	go func() {
		defer close(probeDone)
		for {
			select {
			case <-stop:
				return
			default:
			}
			attempts.Add(1)
			if err := handoffTestStatus(t, addr); err != nil {
				failures.Add(1)
				t.Logf("probe %d: %v", attempts.Load(), err)
			} else {
				successes.Add(1)
			}
			time.Sleep(100 * time.Millisecond)
		}
	}()

	time.Sleep(1100 * time.Millisecond)
	active := api
	for round := 0; round < 2; round++ {
		active = handoffTestTransfer(t, active)
		active = handoffTestTransfer(t, active)
	}
	time.Sleep(1100 * time.Millisecond)
	stopProbe()
	select {
	case <-probeDone:
	case <-time.After(3 * time.Second):
		t.Fatal("HTTP probe did not stop")
	}
	if attempts.Load() < 8 {
		t.Fatalf("too few independent TCP/HTTP probes: %d", attempts.Load())
	}
	if failures.Load() != 0 || successes.Load() != attempts.Load() {
		t.Fatalf("handoff had failed requests: attempts=%d success=%d errors=%d", attempts.Load(), successes.Load(), failures.Load())
	}
	t.Logf("two bidirectional rounds: TCP/HTTP attempts=%d success=%d errors=%d", attempts.Load(), successes.Load(), failures.Load())
}

func TestListenerHandoffRejectsAddressAndRetainsOldListener(t *testing.T) {
	api := handoffTestServer(t, "127.0.0.1:0")
	addr := api.Addr()
	left, right := handoffTestUnixPair(t)
	defer left.Close()
	defer right.Close()
	deadline := time.Now().Add(handoffTimeout)
	_ = left.SetDeadline(deadline)
	_ = right.SetDeadline(deadline)

	var released atomic.Bool
	done := make(chan error, 1)
	go func() {
		done <- sendListener(left, api, func() { released.Store(true) })
	}()
	if _, err := receiveListener(right, "127.0.0.1:1"); err == nil {
		t.Fatal("accepted a listener with a mismatched address")
	}
	select {
	case err := <-done:
		if err == nil {
			t.Fatal("sender reported success after receiver rejection")
		}
	case <-time.After(handoffTimeout + 100*time.Millisecond):
		t.Fatal("sender did not time out after receiver rejection")
	}
	if released.Load() {
		t.Fatal("sender released its old listener after receiver rejection")
	}
	if err := handoffTestStatus(t, addr); err != nil {
		t.Fatalf("old listener stopped answering after rejected handoff: %v", err)
	}
}
