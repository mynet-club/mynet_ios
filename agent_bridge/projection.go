package main

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"syscall"
	"time"
)

// The app and PacketTunnel have separate runtimes but one App Group.
// Never block extension shutdown on a suspended process holding the lock.
func (a *mobileAgent) lockProjection(ctx context.Context) (func(), error) {
	f, err := os.OpenFile(filepath.Join(a.homeDir, "var", "projection.lock"), os.O_CREATE|os.O_RDWR|syscall.O_NOFOLLOW, 0600)
	if err != nil {
		return nil, err
	}
	for {
		if err = ctx.Err(); err != nil {
			break
		}
		err = syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB)
		if err == nil {
			return func() { _ = f.Close() }, nil
		}
		if !errors.Is(err, syscall.EWOULDBLOCK) {
			break
		}
		select {
		case <-ctx.Done():
		case <-time.After(50 * time.Millisecond):
		}
	}
	_ = f.Close()
	return nil, err
}

func (a *mobileAgent) change(fn func() error) (uint64, error) {
	return a.control.ChangeGeneration(func() error {
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		unlock, err := a.lockProjection(ctx)
		if err != nil {
			return err
		}
		defer unlock()
		return fn()
	})
}
