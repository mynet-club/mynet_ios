package main

import (
	"encoding/json"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"

	"github.com/mynet-club/mynet_agent/shared/config"
	"github.com/mynet-club/mynet_agent/shared/utils"
)

func readActiveMode() (mode, tenantID, nodeID string) {
	home := os.Getenv("MYNET_HOME")
	if home == "" {
		return "", "", ""
	}
	config.MigrateLegacyModeFile(home)
	raw, err := os.ReadFile(filepath.Join(home, "conf", "mode.json"))
	if err != nil {
		return "", "", ""
	}
	var m struct {
		Mode   string `json:"mode"`
		Active struct {
			TenantID string `json:"tenant_id"`
			NodeID   string `json:"node_id"`
		} `json:"active"`
	}
	if json.Unmarshal(raw, &m) != nil {
		return "", "", ""
	}
	return strings.TrimSpace(m.Mode), strings.TrimSpace(m.Active.TenantID), strings.TrimSpace(m.Active.NodeID)
}

func resolveNodeConfDir(nodeID string) string {
	if nodeID == "" {
		_, _, nodeID = readActiveMode()
	}
	if nodeID == "" {
		return ""
	}
	if dir, err := utils.NodeRuntimeDir(utils.NodeFormOnline, nodeID); err == nil {
		if _, err := os.Stat(filepath.Join(dir, "node.conf")); err == nil {
			return dir
		}
		// Return expected dir even before first apply so caller knows target path
		return dir
	}
	return ""
}

func canonicalGatewayURL(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	if !strings.Contains(s, "://") {
		s = "wss://" + s
	}
	u, err := url.Parse(s)
	if err != nil || u.Host == "" || u.User != nil || u.RawQuery != "" || u.Fragment != "" {
		return ""
	}
	if !validGatewayHost(u) {
		return ""
	}
	scheme := "wss"
	switch strings.ToLower(u.Scheme) {
	case "ws", "http":
		scheme = "ws"
	case "wss", "https":
		scheme = "wss"
	default:
		return ""
	}
	return utils.NormalizeGatewayURL(scheme + "://" + u.Host + u.Path)
}

func validGatewayHost(u *url.URL) bool {
	hostname := strings.ToLower(u.Hostname())
	if hostname == "" || len(hostname) > 253 {
		return false
	}
	if port := u.Port(); port != "" {
		p, err := strconv.Atoi(port)
		if err != nil || p < 1 || p > 65535 {
			return false
		}
	}
	if net.ParseIP(hostname) != nil || hostname == "localhost" {
		return true
	}
	labels := strings.Split(hostname, ".")
	if len(labels) < 2 {
		return false
	}
	for _, label := range labels {
		if label == "" || len(label) > 63 || label[0] == '-' || label[len(label)-1] == '-' {
			return false
		}
		for _, r := range label {
			if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') || r == '-' {
				continue
			}
			return false
		}
	}
	for _, r := range labels[len(labels)-1] {
		if r >= 'a' && r <= 'z' {
			return true
		}
	}
	return false
}
