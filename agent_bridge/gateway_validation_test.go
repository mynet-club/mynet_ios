package main

import (
	"context"
	"strings"
	"testing"
)

func TestCanonicalGatewayURLValidation(t *testing.T) {
	good := map[string]string{
		"gw.mynet.club":                   "wss://gw.mynet.club/v1/node/connect",
		"https://gw.mynet.club":           "wss://gw.mynet.club/v1/node/connect",
		"wss://gw.mynet.club:8443/custom": "wss://gw.mynet.club:8443/custom",
		"http://192.168.1.5:8080":         "ws://192.168.1.5:8080/v1/node/connect",
		"localhost:8080":                  "wss://localhost:8080/v1/node/connect",
		"  https://demo-1.mynet.club  ":   "wss://demo-1.mynet.club/v1/node/connect",
	}
	for in, want := range good {
		if got := canonicalGatewayURL(in); got != want {
			t.Errorf("canonicalGatewayURL(%q) = %q, want %q", in, got, want)
		}
	}

	bad := []string{
		"",
		"badhost!",
		"badhost",
		"wss://",
		"wss://-bad.mynet.club",
		"wss://bad-.mynet.club",
		"wss://999.1.1.1",
		"wss://gw.mynet.club?x=1",
		"ftp://gw.mynet.club",
	}
	for _, in := range bad {
		if got := canonicalGatewayURL(in); got != "" {
			t.Errorf("canonicalGatewayURL(%q) = %q, want empty", in, got)
		}
	}
}

func TestSyncBundleUnboundFriendlyError(t *testing.T) {
	t.Setenv("MYNET_HOME", t.TempDir())
	t.Setenv("MYNET_GATEWAYS", "")
	a := &mobileAgent{}
	_, _, _, err := a.syncBundleNow(context.Background(), true)
	if err == nil {
		t.Fatal("expected error for unbound device")
	}
	if !strings.Contains(err.Error(), "尚未绑定设备") {
		t.Fatalf("expected friendly unbound error, got %v", err)
	}
}
