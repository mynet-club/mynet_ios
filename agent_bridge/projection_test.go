package main

import (
	"context"
	"errors"
	"os"
	"testing"
	"time"
)

func TestAppGroupProjectionLock(t *testing.T) {
	home := t.TempDir()
	if err := os.Mkdir(home+"/var", 0700); err != nil {
		t.Fatal(err)
	}
	app, extension := &mobileAgent{homeDir: home}, &mobileAgent{homeDir: home}
	release, err := app.lockProjection(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 100*time.Millisecond)
	defer cancel()
	_, err = extension.lockProjection(ctx)
	release()
	if !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("second writer entered: %v", err)
	}
	unlock, err := extension.lockProjection(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	unlock()
}

func TestTunnelOwnership(t *testing.T) {
	home := t.TempDir()
	if err := os.Mkdir(home+"/var", 0700); err != nil {
		t.Fatal(err)
	}
	check := func(tunnel, passive bool) {
		t.Helper()
		st, err := sharedState(home, tunnel)
		if err != nil || st.Passive != passive {
			t.Fatal(st, err)
		}
		t.Logf("tunnel=%v passive=%v", tunnel, passive)
	}
	check(false, false)
	a := mobileAgent{homeDir: home}
	release, err := a.lockFile(context.Background(), "tunnel.control")
	if err != nil {
		t.Fatal(err)
	}
	check(false, true)
	check(true, false)
	release()
	check(false, false)
}
