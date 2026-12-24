package main

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"syscall"
	"time"

	"github.com/mynet-club/mynet_agent/mynetd/embedded"
)

// The app and PacketTunnel have separate runtimes but one App Group.
// Never block extension shutdown on a suspended process holding the lock.
func (a *mobileAgent) lockProjection(ctx context.Context) (func(), error) {
	return a.lockFile(ctx, "projection.lock")
}

func (a *mobileAgent) lockFile(ctx context.Context, name string) (func(), error) {
	f, err := os.OpenFile(filepath.Join(a.homeDir, "var", name), os.O_CREATE|os.O_RDWR|syscall.O_NOFOLLOW, 0600)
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
		return embedded.ChangeEpoch(a.epochPath(), fn)
	})
}

func (a *mobileAgent) epochPath() string { return filepath.Join(a.homeDir, "var", "identity.epoch") }

// PacketTunnel holds the exclusive descriptor until its workers have joined.
// A short shared probe distinguishes ownership from I/O failure.
func sharedState(home string, tunnel bool) (embedded.SharedState, error) {
	var state embedded.SharedState
	epoch, err := embedded.ReadEpoch(filepath.Join(home, "var", "identity.epoch"))
	if err != nil {
		return state, err
	}
	state.Epoch = epoch
	if tunnel {
		return state, nil
	}
	state.Passive, err = tunnelOwnsControl(home)
	return state, err
}

func tunnelOwnsControl(home string) (bool, error) {
	f, err := os.OpenFile(filepath.Join(home, "var", "tunnel.control"), os.O_CREATE|os.O_RDWR|syscall.O_NOFOLLOW, 0600)
	if err != nil {
		return false, err
	}
	defer f.Close()
	err = syscall.Flock(int(f.Fd()), syscall.LOCK_SH|syscall.LOCK_NB)
	if errors.Is(err, syscall.EWOULDBLOCK) {
		return true, nil
	}
	return false, err
}

// The tunnel lock signals priority. Wait for the app to drain before
// connecting. A marker (not a long-held app flock) tolerates suspension:
// after a crash or suspension the extension must still be able to connect.
func controlHandoff(home string, tunnel bool) func(context.Context) (func(), error) {
	path := filepath.Join(home, "var", "app.control")
	return func(ctx context.Context) (func(), error) {
		if !tunnel {
			f, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|syscall.O_NOFOLLOW, 0600)
			if err != nil {
				return nil, err
			}
			if err = f.Close(); err != nil {
				return nil, err
			}
			return func() { _ = os.Remove(path) }, nil
		}
		deadline := time.NewTimer(3 * time.Second)
		defer deadline.Stop()
		tick := time.NewTicker(50 * time.Millisecond)
		defer tick.Stop()
		for {
			if _, err := os.Lstat(path); os.IsNotExist(err) {
				return nil, nil
			} else if err != nil {
				return nil, err
			}
			select {
			case <-ctx.Done():
				return nil, ctx.Err()
			case <-deadline.C:
				return nil, nil
			case <-tick.C:
			}
		}
	}
}
