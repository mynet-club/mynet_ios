package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/mynet-club/mynet_agent/mynet/keys"
	"github.com/mynet-club/mynet_agent/shared"
	"github.com/mynet-club/mynet_agent/shared/config"
	"github.com/mynet-club/mynet_agent/shared/utils"
)

const (
	bundlePath    = "/api/v1/node/bundle"
	heartbeatPath = "/api/v1/node/heartbeat"
	devInfoPath   = "/api/v1/node/deviceinfo"
)

type nodeIdentity struct {
	nodeID string
	signer *keys.NodeFaceSigner
}

type vpnStatsSnapshot struct {
	Running     bool
	LocalIP     string
	PeersOnline int
	PeersTotal  int
	RxBytes     uint64
	TxBytes     uint64
	StartedAt   int64
}

// Field order strictly matches mynet_agent/cmd/mynetd/heartbeat.go & HeartbeatRequest.php.
type heartbeatPayload struct {
	NodeID          int64        `json:"node_id"`
	Timestamp       int64        `json:"timestamp"`
	CPUUsage        float64      `json:"cpu_usage"`
	MemoryUsage     float64      `json:"memory_usage"`
	DiskUsage       float64      `json:"disk_usage"`
	ConnectionCount int          `json:"connection_count"`
	VPNInterfaces   []vpnIfaceHB `json:"vpn_interfaces,omitempty"`
	NodeMonitor     *nodeMonitor `json:"node_monitor,omitempty"`
}

type vpnIfaceHB struct {
	Type       string `json:"type"`
	Ifname     string `json:"ifname"`
	Status     string `json:"status"`
	IP         string `json:"ip,omitempty"`
	PeersCount int    `json:"peers_count,omitempty"`
}

type nodeMonitor struct {
	NodeSelf nodeSelf `json:"node_self"`
}

type nodeSelf struct {
	IsRunning      bool   `json:"is_running"`
	ConnectedPeers int    `json:"connected_peers"`
	TotalPeers     int    `json:"total_peers"`
	UptimeSeconds  int64  `json:"uptime_seconds"`
	LastActiveAt   int64  `json:"last_active_at"`
	RxBytes        uint64 `json:"rx_bytes"`
	TxBytes        uint64 `json:"tx_bytes"`
	WanIP          string `json:"wanip,omitempty"`
	WanIPv4        string `json:"wan_ipv4,omitempty"`
}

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

func loadNodeIdentity() (*nodeIdentity, error) {
	home := os.Getenv("MYNET_HOME")
	if home == "" {
		return nil, fmt.Errorf("MYNET_HOME not set")
	}
	mode, tenantID, nodeID := readActiveMode()
	space := filepath.Join(home, "conf", "local")
	if mode == "online" && tenantID != "" {
		space = filepath.Join(home, "conf", "online", tenantID)
	}
	dir := utils.ResolveKeysDir(space, nodeID)
	priv, err := keys.LoadNodePrivateKey(dir)
	if err != nil {
		return nil, fmt.Errorf("load node private key (%s): %w", dir, err)
	}
	backPub := ""
	if metaB, err := os.ReadFile(filepath.Join(dir, "meta.json")); err == nil {
		var meta struct {
			NodeID     string `json:"node_id"`
			BackPubHex string `json:"back_pub_hex"`
		}
		if json.Unmarshal(metaB, &meta) == nil {
			if meta.NodeID != "" {
				nodeID = meta.NodeID
			}
			backPub = strings.TrimSpace(meta.BackPubHex)
		}
	}
	if nodeID == "" {
		return nil, fmt.Errorf("active node_id missing")
	}
	if backPub == "" {
		return nil, fmt.Errorf("back_pub_hex missing in %s/meta.json", dir)
	}
	signer, err := keys.NewNodeFaceSigner(priv, backPub)
	if err != nil {
		return nil, fmt.Errorf("init node signer: %w", err)
	}
	return &nodeIdentity{nodeID: nodeID, signer: signer}, nil
}

// canonicalGatewayURL 把用户输入/简写归一成 **WS 拨号 URL**（wss://host/v1/node/connect）。
// gateways.json 的权威形态 = WS 拨号 URL（utils.DefaultGateway 约定）；
// transport 直接把它当拨号地址，relay 基址另由 relayBaseFromGateway 推导。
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

// relayBaseFromGateway 把网关 URL 归一成 relay HTTP 基址（scheme://host）。
func relayBaseFromGateway(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	if !strings.Contains(s, "://") {
		s = "https://" + s
	}
	u, err := url.Parse(s)
	if err != nil || u.Host == "" {
		return ""
	}
	scheme := strings.ToLower(u.Scheme)
	if scheme == "wss" {
		scheme = "https"
	} else if scheme == "ws" {
		scheme = "http"
	}
	return scheme + "://" + u.Host
}

func gatewayRelayBases(gateways []string) []string {
	var out []string
	for _, g := range gateways {
		norm := relayBaseFromGateway(g)
		if norm == "" {
			continue
		}
		out = append(out, norm+"/v1/relay")
	}
	return out
}

type nodeHTTPClient struct {
	hc    *http.Client
	mu    sync.Mutex
	etagP string
	bundP string
}

func newNodeHTTPClient() *nodeHTTPClient {
	vdir := shared.VarDir()
	return &nodeHTTPClient{
		hc:    &http.Client{Timeout: 15 * time.Second},
		bundP: filepath.Join(vdir, "bundle.json"),
		etagP: filepath.Join(vdir, "bundle.etag"),
	}
}

func (c *nodeHTTPClient) doSigned(
	ctx context.Context,
	id *nodeIdentity,
	gateways []string,
	method, backPath string,
	sendBody, signBody []byte,
	extra map[string]string,
) (int, http.Header, []byte, error) {
	bases := gatewayRelayBases(gateways)
	if len(bases) == 0 {
		return 0, nil, nil, fmt.Errorf("no gateways configured")
	}
	ts := fmt.Sprintf("%d", time.Now().Unix())
	sig := id.signer.Sign(method, backPath, ts, string(signBody))

	var lastErr error
	for _, base := range bases {
		target := base + "?path=" + url.QueryEscape(backPath)
		req, err := http.NewRequestWithContext(ctx, method, target, bytes.NewReader(sendBody))
		if err != nil {
			lastErr = err
			continue
		}
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("X-Node-Id", id.nodeID)
		req.Header.Set("X-Timestamp", ts)
		req.Header.Set("X-Node-Signature", sig)
		for k, v := range extra {
			req.Header.Set(k, v)
		}
		resp, err := c.hc.Do(req)
		if err != nil {
			lastErr = err
			if ctx.Err() != nil {
				return 0, nil, nil, err
			}
			continue
		}
		raw, readErr := io.ReadAll(io.LimitReader(resp.Body, 4<<20))
		resp.Body.Close()
		if readErr != nil {
			return resp.StatusCode, resp.Header, nil, readErr
		}
		return resp.StatusCode, resp.Header, raw, nil
	}
	return 0, nil, nil, lastErr
}

func (c *nodeHTTPClient) fetchBundle(ctx context.Context, id *nodeIdentity, gateways []string, force bool) (updated bool, err error) {
	c.mu.Lock()
	defer c.mu.Unlock()

	var extra map[string]string
	if !force {
		if raw, rerr := os.ReadFile(c.etagP); rerr == nil {
			if etag := strings.TrimSpace(string(raw)); etag != "" {
				extra = map[string]string{"If-None-Match": etag}
			}
		}
	}
	code, hdr, body, err := c.doSigned(ctx, id, gateways, http.MethodGet, bundlePath, nil, nil, extra)
	if err != nil {
		return false, err
	}
	if code == http.StatusNotModified {
		return false, nil
	}
	if code != http.StatusOK {
		msg := string(body)
		if len(msg) > 240 {
			msg = msg[:240]
		}
		return false, fmt.Errorf("fetch bundle HTTP %d: %s", code, msg)
	}
	if err := os.MkdirAll(filepath.Dir(c.bundP), 0o755); err != nil {
		return false, err
	}
	tmp := c.bundP + ".tmp"
	if err := os.WriteFile(tmp, body, 0o600); err != nil {
		return false, err
	}
	if err := os.Rename(tmp, c.bundP); err != nil {
		return false, err
	}
	if etag := strings.TrimSpace(hdr.Get("ETag")); etag != "" {
		_ = os.WriteFile(c.etagP, []byte(etag+"\n"), 0o644)
	}
	return true, nil
}

func encodeNoEscape(v any) ([]byte, error) {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(v); err != nil {
		return nil, err
	}
	return bytes.TrimSuffix(buf.Bytes(), []byte("\n")), nil
}

func (c *nodeHTTPClient) sendHeartbeat(ctx context.Context, id *nodeIdentity, gateways []string, st vpnStatsSnapshot, wanIP string) (string, error) {
	nid, err := strconv.ParseInt(id.nodeID, 10, 64)
	if err != nil {
		return "", fmt.Errorf("invalid node_id %q: %w", id.nodeID, err)
	}
	now := time.Now().Unix()
	uptime := int64(0)
	if st.Running && st.StartedAt > 0 && now >= st.StartedAt {
		uptime = now - st.StartedAt
	}
	statusStr := "down"
	if st.Running {
		statusStr = "up"
	}
	ifaces := []vpnIfaceHB{{
		Type:       "gnb",
		Ifname:     "tun0",
		Status:     statusStr,
		IP:         st.LocalIP,
		PeersCount: st.PeersOnline,
	}}
	base := heartbeatPayload{
		NodeID:          nid,
		Timestamp:       now,
		CPUUsage:        0,
		MemoryUsage:     0,
		DiskUsage:       0,
		ConnectionCount: st.PeersOnline,
		VPNInterfaces:   ifaces,
	}
	signBody, err := encodeNoEscape(base)
	if err != nil {
		return "", err
	}
	full := base
	full.NodeMonitor = &nodeMonitor{
		NodeSelf: nodeSelf{
			IsRunning:      st.Running,
			ConnectedPeers: st.PeersOnline,
			TotalPeers:     st.PeersTotal,
			UptimeSeconds:  uptime,
			LastActiveAt:   now,
			RxBytes:        st.RxBytes,
			TxBytes:        st.TxBytes,
			WanIP:          wanIP,
			WanIPv4:        wanIP,
		},
	}
	sendBody, err := encodeNoEscape(full)
	if err != nil {
		return "", err
	}
	code, _, raw, err := c.doSigned(ctx, id, gateways, http.MethodPost, heartbeatPath, sendBody, signBody, nil)
	if err != nil {
		return "", err
	}
	if code != http.StatusOK && code != http.StatusCreated {
		msg := string(raw)
		if len(msg) > 240 {
			msg = msg[:240]
		}
		return "", fmt.Errorf("heartbeat HTTP %d: %s", code, msg)
	}
	var resp struct {
		ObservedIP string `json:"observed_ip"`
	}
	_ = json.Unmarshal(raw, &resp)
	return strings.TrimSpace(resp.ObservedIP), nil
}

func (c *nodeHTTPClient) reportDeviceInfo(ctx context.Context, id *nodeIdentity, gateways []string, deviceName string) error {
	if deviceName == "" {
		deviceName = "ios"
	}
	payload := map[string]any{
		"hostname":      deviceName,
		"os":            "ios",
		"arch":          runtime.GOARCH,
		"agent_version": "ios-" + utils.AppVersion,
	}
	body, err := encodeNoEscape(payload)
	if err != nil {
		return err
	}
	code, _, raw, err := c.doSigned(ctx, id, gateways, http.MethodPatch, devInfoPath, body, body, nil)
	if err != nil {
		return err
	}
	if code < 200 || code >= 300 {
		msg := string(raw)
		if len(msg) > 200 {
			msg = msg[:200]
		}
		return fmt.Errorf("deviceinfo HTTP %d: %s", code, msg)
	}
	return nil
}
