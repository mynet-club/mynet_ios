//go:build darwin && !ios

package main

import (
	"context"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/mynet-club/mynet_agent/mynet/keys"
	"github.com/mynet-club/mynet_agent/mynetd/embedded"
	"github.com/mynet-club/mynet_agent/shared/domain"
	"github.com/mynet-club/mynet_agent/shared/utils"
)

// Two host processes, one directory, no Apple entitlements or live identities.
func TestControlHandoff(t *testing.T) {
	tunnel := os.Getenv("MYNET_TEST_TUNNEL_CHILD") == "1"
	var a mobileAgent
	start := func(home string) {
		a.homeDir = home
		if tunnel {
			ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
			defer cancel()
			release, err := a.lockFile(ctx, "tunnel.control")
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(release)
		}
		err := a.control.Start(embedded.Config{EnterControl: controlHandoff(home, tunnel), Shared: func() (embedded.SharedState, error) { return sharedState(home, tunnel) }, LockProjection: a.lockProjection, Apply: func() error { return nil }})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(a.control.Stop)
	}
	if tunnel {
		start(os.Getenv("MYNET_HOME"))
		_, err := io.Copy(io.Discard, os.Stdin)
		if err != nil {
			t.Fatal(err)
		}
		return
	}
	home := t.TempDir()
	t.Setenv("MYNET_HOME", home)
	t.Setenv("MYNET_DATA_HOME", filepath.Join(home, "var"))
	must := func(err error) {
		t.Helper()
		if err != nil {
			t.Fatal(err)
		}
	}
	must(os.Mkdir(filepath.Join(home, "var"), 0700))
	dir, err := utils.NodeRuntimePath(utils.NodeFormOnline, "42")
	must(err)
	must(os.MkdirAll(dir, 0700))
	priv, pub, algo, err := keys.GenerateNodeKeys("gnb")
	must(err)
	must(keys.WriteNodeKeys(dir, priv, pub, algo, "42", strings.Repeat("b", 64)))
	mode, err := domain.NewModeFile(domain.ModeOnline, domain.ActiveTarget{TenantID: "t", NodeID: "42"})
	must(err)
	raw, err := domain.EncodePretty(mode)
	must(err)
	must(os.WriteFile(filepath.Join(home, "conf", "mode.json"), raw, 0600))
	var active, peak, connections, beats, pulls atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.EqualFold(r.Header.Get("Upgrade"), "websocket") {
			c, err := websocket.Accept(w, r, nil)
			if err != nil {
				return
			}
			defer c.CloseNow()
			connections.Add(1)
			n := active.Add(1)
			defer active.Add(-1)
			if n > 1 {
				t.Errorf("overlapping sockets: %d", n)
			}
			if n > peak.Load() {
				peak.Store(n)
			}
			for {
				if _, _, err := c.Read(r.Context()); err != nil {
					return
				}
			}
		}
		switch r.URL.Query().Get("path") {
		case "/api/v1/node/heartbeat":
			beats.Add(1)
		case "/api/v1/node/bundle":
			pulls.Add(1)
			fmt.Fprint(w, `{"schema_version":2,"generation":"r1","checksum":"sha256:d7aac4199f91ef9cf7b381e93d9be23da86d9389a58a13954f2ad05b213782b5","generated_at":"2026-01-01T00:00:00Z","driver":"gnb","node":{"id":"42"},"network":{}}`)
			return
		}
		fmt.Fprint(w, "{}")
	}))
	t.Cleanup(srv.Close)
	t.Setenv("MYNET_GATEWAYS", "ws"+strings.TrimPrefix(srv.URL, "http")+"/v1/node/connect")
	start(home)
	await := func(stage int32, app bool) {
		t.Helper()
		end := time.Now().Add(7 * time.Second)
		for time.Now().Before(end) {
			if connections.Load() == stage && active.Load() == 1 && beats.Load() == stage && pulls.Load() == stage && a.control.Status().Connected == app {
				t.Logf("app=%t active=1 ws/heartbeat/bundle totals=%d peak=%d", app, stage, peak.Load())
				return
			}
			time.Sleep(25 * time.Millisecond)
		}
		t.Fatal("handoff failed", stage, connections.Load(), active.Load(), beats.Load(), pulls.Load(), a.control.Status().Connected)
	}
	await(1, true)
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestControlHandoff$", "-test.v")
	cmd.Env = append(os.Environ(), "MYNET_TEST_TUNNEL_CHILD=1")
	cmd.Stdout, cmd.Stderr = os.Stdout, os.Stderr
	stdin, err := cmd.StdinPipe()
	must(err)
	must(cmd.Start())
	t.Log("parent/child", os.Getpid(), cmd.Process.Pid)
	defer func() {
		if cmd.ProcessState == nil {
			cancel()
			_ = cmd.Wait()
		}
	}()
	await(2, false)
	must(stdin.Close())
	must(cmd.Wait())
	await(3, true)
	a.control.Stop()
}
