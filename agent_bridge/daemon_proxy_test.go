package main

import (
	"bytes"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"testing"

	"github.com/mynet-club/mynet_agent/mynet"
	"github.com/mynet-club/mynet_agent/mynetd/localapi"
	"github.com/mynet-club/mynet_agent/shared/config"
	"github.com/mynet-club/mynet_agent/shared/domain"
	"github.com/mynet-club/mynet_agent/shared/proxysync"
)

func TestSetProxyPolicyIOSWiring(t *testing.T) {
	home := t.TempDir()
	t.Setenv("MYNET_HOME", home)
	nodeID := "6033913161170581"
	nodeDir := filepath.Join(home, "conf", "online", nodeID)
	if err := os.MkdirAll(nodeDir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(home, "conf", "local"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(home, "conf", "mode.json"), []byte(`{"schema":2,"mode":"online","active":{"tenant_id":"t1","node_id":"`+nodeID+`"}}`), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(nodeDir, "node.conf"), []byte("nodeid "+nodeID+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(nodeDir, "route.conf"), []byte(nodeID+"|10.182.236.187|255.255.255.0\n4997342800601732|10.182.236.180|255.255.255.255\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	mynet.GNBProxySupported = func() (bool, string) {
		return true, "embedded libgnb_ios.a (p2-route-proxy)"
	}

	a := &mobileAgent{homeDir: home}
	srv := localapi.NewServer(localapi.Config{Listen: "127.0.0.1:18096"})
	srv.Ops = a.opsForLocalAPI
	srv.ProxyLoad = config.LoadProxyIntent
	srv.ProxySave = config.SaveProxyIntent
	srv.ProxySyncPlugin = func(p *domain.ProxyPolicy) error {
		return proxysync.SyncPluginProxyFromPolicy(p)
	}
	srv.ProxyPluginExits = func() ([]domain.ProxyExit, int, error) {
		pc, err := proxysync.LoadPluginProxyConfig()
		if err != nil {
			return nil, 0, err
		}
		return pc.Exits, pc.MaxExits, nil
	}
	if err := srv.Start(); err != nil {
		t.Fatal(err)
	}
	defer srv.Close()

	payload := `{"policy":{"enabled":true,"local_only":true,"role":"client","region":"domestic","policy":"whitelist","exits":[{"node_id":"4997342800601732","weight":100,"order":1,"enabled":true,"via":"10.182.236.180"}]}}`
	resp, err := http.Post("http://127.0.0.1:18096/api/v1/plugin/proxy", "application/json", bytes.NewBufferString(payload))
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(resp.Body)

	t.Logf("POST /api/v1/plugin/proxy -> %d: %s", resp.StatusCode, string(body))
	if resp.StatusCode != 200 {
		t.Fatalf("expected 200, got %d: %s", resp.StatusCode, string(body))
	}
	proxyConf, err := os.ReadFile(filepath.Join(nodeDir, "proxy.conf"))
	if err != nil {
		t.Fatalf("proxy.conf not written to %s: %v", nodeDir, err)
	}
	t.Logf("proxy.conf:\n%s", string(proxyConf))
}
