package main

import (
	"context"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/mynet-club/mynet_agent/mynetd/embedded"
)

func newLocalAPITestAgent(t *testing.T) *mobileAgent {
	t.Helper()
	home := t.TempDir()
	if err := os.MkdirAll(filepath.Join(home, "var"), 0o700); err != nil {
		t.Fatal(err)
	}
	return &mobileAgent{
		homeDir:        home,
		started:        true,
		localAPIListen: "127.0.0.1:0",
		tasks:          embedded.NewTasks(),
	}
}

func localAPIAddress(t *testing.T, a *mobileAgent) string {
	t.Helper()
	a.apiMu.Lock()
	defer a.apiMu.Unlock()
	if a.api == nil {
		t.Fatal("localapi is not owned by this process")
	}
	return a.api.Addr()
}

func requireLocalAPIStatus(t *testing.T, addr string) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, "http://"+addr+"/api/v1/status", nil)
	if err != nil {
		t.Fatal(err)
	}
	resp, err := (&http.Client{Timeout: 2 * time.Second}).Do(req)
	if err != nil {
		t.Fatalf("GET /api/v1/status at %s: %v", addr, err)
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, 4096))
	if err != nil {
		t.Fatal(err)
	}
	if resp.StatusCode != http.StatusOK || !strings.Contains(string(body), `"daemon":"mynetd"`) {
		t.Fatalf("status=%d body=%s", resp.StatusCode, body)
	}
}

func requireLocalAPIClosed(t *testing.T, addr string) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 500*time.Millisecond)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, "http://"+addr+"/api/v1/status", nil)
	if err != nil {
		t.Fatal(err)
	}
	resp, err := (&http.Client{Timeout: 500 * time.Millisecond}).Do(req)
	if err == nil {
		resp.Body.Close()
		t.Fatalf("localapi still answered after release: HTTP %d", resp.StatusCode)
	}
}

func requireNoLocalAPI(t *testing.T, a *mobileAgent) {
	t.Helper()
	a.apiMu.Lock()
	defer a.apiMu.Unlock()
	if a.api != nil {
		t.Fatal("localapi listener remains owned")
	}
}

func TestReconcileLocalAPIFollowsTunnelControlLease(t *testing.T) {
	a := newLocalAPITestAgent(t)
	t.Cleanup(a.Stop)
	a.reconcileLocalAPI()
	first := localAPIAddress(t, a)
	requireLocalAPIStatus(t, first)

	release, err := a.lockFile(context.Background(), "tunnel.control")
	if err != nil {
		t.Fatal(err)
	}
	a.reconcileLocalAPI()
	requireNoLocalAPI(t, a)
	requireLocalAPIClosed(t, first)

	release()
	a.reconcileLocalAPI()
	second := localAPIAddress(t, a)
	requireLocalAPIStatus(t, second)
}

func TestReconcileLocalAPIBackgroundAndStop(t *testing.T) {
	a := newLocalAPITestAgent(t)
	a.reconcileLocalAPI()
	first := localAPIAddress(t, a)
	requireLocalAPIStatus(t, first)

	a.setBackground(true)
	requireNoLocalAPI(t, a)
	requireLocalAPIClosed(t, first)
	a.setBackground(false)
	second := localAPIAddress(t, a)
	requireLocalAPIStatus(t, second)

	a.Stop()
	requireNoLocalAPI(t, a)
	a.setBackground(false)
	requireNoLocalAPI(t, a)
}
