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
