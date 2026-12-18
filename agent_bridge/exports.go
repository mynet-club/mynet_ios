package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"
	"unsafe"

	"github.com/mynet-club/mynet_agent/mynet"
	"github.com/mynet-club/mynet_agent/mynetd"
	"github.com/mynet-club/mynet_agent/shared/creds"
)

func toCJSON(v any) *C.char {
	b, err := json.Marshal(v)
	if err != nil {
		b = []byte(`{"ok":false,"error":"json marshal failed"}`)
	}
	return C.CString(string(b))
}

func errResp(msg string) *C.char {
	return toCJSON(map[string]any{"ok": false, "error": msg})
}

//export MynetFreeString
func MynetFreeString(ptr *C.char) {
	if ptr != nil {
		C.free(unsafe.Pointer(ptr))
	}
}

//export MynetAgentStart
func MynetAgentStart(homeDirC, defaultGatewayC, deviceNameC *C.char) *C.char {
	homeDir := C.GoString(homeDirC)
	defaultGW := C.GoString(defaultGatewayC)
	devName := C.GoString(deviceNameC)
	if err := globalAgent.Start(homeDir, defaultGW, devName); err != nil {
		return errResp(err.Error())
	}
	return toCJSON(map[string]any{"ok": true, "local_api": mynetd.DefaultLocalAPI})
}

//export MynetAgentStop
func MynetAgentStop() {
	globalAgent.Stop()
}

//export MynetAgentSetGateway
func MynetAgentSetGateway(gatewayC *C.char) *C.char {
	raw := strings.TrimSpace(C.GoString(gatewayC))
	norm := canonicalGatewayURL(raw)
	if norm == "" {
		return errResp("无效的网关地址，请输入如 gw.mynet.club 或 https://xxx.mynet.club")
	}
	globalAgent.mu.Lock()
	home := globalAgent.homeDir
	globalAgent.mu.Unlock()
	if home == "" {
		return errResp("agent 尚未初始化")
	}
	if err := writeGatewaysJSON(home, []string{norm}); err != nil {
		return errResp(err.Error())
	}
	globalAgent.triggerReload()
	return toCJSON(map[string]any{"ok": true, "gateway": norm})
}

//export MynetAgentLogin
func MynetAgentLogin(emailC, passwordC, tenantC *C.char) *C.char {
	email := strings.TrimSpace(C.GoString(emailC))
	password := C.GoString(passwordC)
	tenant := strings.TrimSpace(C.GoString(tenantC))
	if email == "" || password == "" {
		return errResp("邮箱和密码不能为空")
	}
	args := []string{"auth", "login", "--email", email, "--password", password}
	if tenant != "" {
		args = append(args, "--tenant", tenant)
	}
	stdout, stderr, rc := globalAgent.runMynet(args)
	if rc != 0 {
		msg := strings.TrimSpace(stderr)
		if msg == "" {
			msg = strings.TrimSpace(stdout)
		}
		return errResp(msg)
	}
	c := creds.LoadCredential()
	resp := map[string]any{
		"ok":     true,
		"output": strings.TrimSpace(stdout),
	}
	if c != nil {
		resp["email"] = c.UserEmail
		resp["tenant_id"] = c.TenantID
	}
	return toCJSON(resp)
}

//export MynetAgentLogout
func MynetAgentLogout() *C.char {
	stdout, stderr, rc := globalAgent.runMynet([]string{"auth", "logout"})
	if rc != 0 {
		msg := strings.TrimSpace(stderr)
		if msg == "" {
			msg = strings.TrimSpace(stdout)
		}
		return errResp(msg)
	}
	return toCJSON(map[string]any{"ok": true})
}

//export MynetAgentListNodes
func MynetAgentListNodes() *C.char {
	hc := &http.Client{Timeout: 15 * time.Second}
	resp, err := hc.Get("http://" + mynetd.DefaultLocalAPI + "/api/v1/config/cloud")
	if err != nil {
		return errResp("请求本机 localapi 失败: " + err.Error())
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, 4<<20))
	if err != nil {
		return errResp("读取节点列表失败: " + err.Error())
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return errResp(fmt.Sprintf("获取节点列表失败 (HTTP %d): %s", resp.StatusCode, strings.TrimSpace(string(body))))
	}
	var parsed any
	if err := json.Unmarshal(body, &parsed); err != nil {
		return errResp("解析节点列表失败: " + err.Error())
	}
	return toCJSON(map[string]any{"ok": true, "data": parsed})
}

//export MynetAgentClaimNode
func MynetAgentClaimNode(nodeIDC *C.char) *C.char {
	nodeID := strings.TrimSpace(C.GoString(nodeIDC))
	if nodeID == "" {
		return errResp("node_id 不能为空")
	}
	stdout, stderr, rc := globalAgent.runMynet([]string{"node", "claim", nodeID})
	if rc != 0 {
		msg := strings.TrimSpace(stderr)
		if msg == "" {
			msg = strings.TrimSpace(stdout)
		}
		return errResp(msg)
	}
	// Apply bundle & trigger WS/heartbeat reload
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	nid, confDir, updated, serr := globalAgent.syncBundleNow(ctx, true)
	globalAgent.triggerReload()
	if serr != nil {
		// Even if bundle sync had a warning, claim may have already written bundle; try local apply
		_, _, _ = globalAgent.runMynet([]string{"apply", "--active"})
		confDir = resolveNodeConfDir(nodeID)
		return toCJSON(map[string]any{
			"ok":       confDir != "",
			"node_id":  nodeID,
			"conf_dir": confDir,
			"warning":  serr.Error(),
			"output":   strings.TrimSpace(stdout),
		})
	}
	return toCJSON(map[string]any{
		"ok":       true,
		"node_id":  nid,
		"conf_dir": confDir,
		"updated":  updated,
		"output":   strings.TrimSpace(stdout),
	})
}

// MynetAgentClaimProbe 在**不消费 token**的前提下回答：这个载荷要绑定哪个节点、本机是否已有它的密钥。
// UI 拿到 has_local_key=true 时先弹确认框，再决定调 ClaimToken 还是 ClaimTokenForce。
//
//export MynetAgentClaimProbe
func MynetAgentClaimProbe(rawInputC *C.char) *C.char {
	raw := C.GoString(rawInputC)
	gw, token, nodeID := parseClaimInput(raw)
	if len(token) != 64 {
		return errResp("未识别到有效的 64 位配对码 / 二维码 Token")
	}
	keyPath := ""
	if nodeID != "" {
		keyPath = mynet.LocalNodeKeyPath(nodeID)
	}
	return toCJSON(map[string]any{
		"ok":            true,
		"gateway":       gw,
		"node_id":       nodeID,
		"has_local_key": keyPath != "",
		"key_path":      keyPath,
		"can_precheck":  nodeID != "",
	})
}

// MynetAgentClaimToken 零登录认领：本机已有该设备时**不会覆盖**，而是返回 needs_confirm。
//
//export MynetAgentClaimToken
func MynetAgentClaimToken(rawInputC *C.char) *C.char {
	return doClaimToken(C.GoString(rawInputC), false)
}

// MynetAgentClaimTokenForce 用户在确认框里选择「重建密钥」后调用。
//
//export MynetAgentClaimTokenForce
func MynetAgentClaimTokenForce(rawInputC *C.char) *C.char {
	return doClaimToken(C.GoString(rawInputC), true)
}

func doClaimToken(raw string, rebuildKeys bool) *C.char {
	gw, token, nodeID := parseClaimInput(raw)
	if len(token) != 64 {
		return errResp("未识别到有效的 64 位配对码 / 二维码 Token")
	}
	if gw != "" {
		globalAgent.mu.Lock()
		home := globalAgent.homeDir
		globalAgent.mu.Unlock()
		if home != "" {
			_ = writeGatewaysJSON(home, []string{gw})
		}
	}
	argv := []string{"node", "claim", "--token", token, "--vpn-type", "gnb"}
	if nodeID != "" {
		argv = append(argv, "--node", nodeID)
	}
	if rebuildKeys {
		argv = append(argv, "--rebuild-keys")
	}
	stdout, stderr, rc := globalAgent.runMynet(argv)
	if rc == 3 {
		msg := strings.TrimSpace(stderr)
		if msg == "" {
			msg = "该设备已在本机绑定过，重建会替换旧私钥并使旧设备/对端失联"
		}
		return toCJSON(map[string]any{
			"ok":            false,
			"needs_confirm": true,
			"node_id":       nodeID,
			"error":         msg,
		})
	}
	if rc != 0 {
		msg := strings.TrimSpace(stderr)
		if msg == "" {
			msg = strings.TrimSpace(stdout)
		}
		return errResp(msg)
	}
	// Immediately pull bundle using the newly minted node keypair & render gnb conf
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	nid, confDir, updated, serr := globalAgent.syncBundleNow(ctx, true)
	globalAgent.triggerReload()
	if serr != nil {
		return errResp("认领成功但拉取配置包失败: " + serr.Error())
	}
	return toCJSON(map[string]any{
		"ok":       true,
		"gateway":  gw,
		"node_id":  nid,
		"conf_dir": confDir,
		"updated":  updated,
		"output":   strings.TrimSpace(stdout),
	})
}

//export MynetAgentSyncBundle
func MynetAgentSyncBundle(forceC C.int) *C.char {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	nid, confDir, updated, err := globalAgent.syncBundleNow(ctx, forceC != 0)
	if err != nil {
		return errResp(err.Error())
	}
	return toCJSON(map[string]any{
		"ok":              true,
		"node_id":         nid,
		"conf_dir":        confDir,
		"updated":         updated,
		"bundle_revision": globalAgent.bundleRev.Load(),
	})
}

//export MynetAgentUpdateVpnStats
func MynetAgentUpdateVpnStats(runningC C.int, localIPC *C.char, peersOnlineC, peersTotalC C.int, rxBytesC, txBytesC C.longlong) {
	rx := uint64(0)
	if rxBytesC > 0 {
		rx = uint64(rxBytesC)
	}
	tx := uint64(0)
	if txBytesC > 0 {
		tx = uint64(txBytesC)
	}
	globalAgent.updateVpnStats(
		runningC != 0,
		strings.TrimSpace(C.GoString(localIPC)),
		int(peersOnlineC),
		int(peersTotalC),
		rx,
		tx,
	)
}

//export MynetAgentGetState
func MynetAgentGetState() *C.char {
	mode, tenantID, nodeID := readActiveMode()
	confDir := resolveNodeConfDir(nodeID)
	cred := creds.LoadCredential()
	gws := globalAgent.currentGateways()
	gw := ""
	if len(gws) > 0 {
		gw = gws[0]
	}

	globalAgent.stateMu.RLock()
	wsConn := globalAgent.wsConnected
	hbOK := globalAgent.heartbeatOK
	hbAt := globalAgent.lastHeartbeatAt
	obsIP := globalAgent.observedIP
	lastErr := globalAgent.lastErr
	globalAgent.stateMu.RUnlock()

	email := ""
	loggedIn := false
	if cred != nil && cred.Token != "" {
		loggedIn = true
		email = cred.UserEmail
		if tenantID == "" {
			tenantID = cred.TenantID
		}
	}

	return toCJSON(map[string]any{
		"ok":                true,
		"started":           globalAgent.isStarted(),
		"gateway":           gw,
		"ws_connected":      wsConn,
		"logged_in":         loggedIn,
		"email":             email,
		"mode":              mode,
		"tenant_id":         tenantID,
		"node_id":           nodeID,
		"conf_dir":          confDir,
		"heartbeat_ok":      hbOK,
		"last_heartbeat_at": hbAt,
		"observed_ip":       obsIP,
		"bundle_revision":   globalAgent.bundleRev.Load(),
		"last_error":        lastErr,
	})
}

//export MynetDnsShouldProxy
func MynetDnsShouldProxy(qname *C.char) C.int {
	if qname == nil {
		return 0
	}
	if globalSmartDNS.ShouldProxy(C.GoString(qname)) {
		return 1
	}
	return 0
}

//export MynetDnsQueryDomestic
func MynetDnsQueryDomestic(req *C.uchar, reqLen C.int, respBuf *C.uchar, respCap C.int) C.int {
	if req == nil || respBuf == nil || reqLen <= 0 || respCap <= 0 {
		return -1
	}
	raw := C.GoBytes(unsafe.Pointer(req), reqLen)
	resp, err := queryDomesticDNS(raw)
	if err != nil || len(resp) == 0 || len(resp) > int(respCap) {
		return -1
	}
	dst := unsafe.Slice((*byte)(unsafe.Pointer(respBuf)), int(respCap))
	copy(dst, resp)
	return C.int(len(resp))
}

//export MynetDnsInit
func MynetDnsInit(homeDirC *C.char) *C.char {
	homeDir := strings.TrimSpace(C.GoString(homeDirC))
	if homeDir == "" {
		return errResp("homeDir is required")
	}
	globalSmartDNS.InitFromHome(homeDir)
	return toCJSON(map[string]any{"ok": true})
}

//export MynetDnsReload
func MynetDnsReload() *C.char {
	cp, cd, bl := globalSmartDNS.ReloadCustom()
	return toCJSON(map[string]any{
		"ok":            true,
		"custom_proxy":  cp,
		"custom_direct": cd,
		"baseline":      bl,
	})
}

//export MynetDnsRefreshBaseline
func MynetDnsRefreshBaseline() *C.char {
	n, err := globalSmartDNS.RefreshBaselineNow()
	if err != nil {
		return errResp(err.Error())
	}
	return toCJSON(map[string]any{
		"ok":       true,
		"baseline": n,
	})
}

func main() {}
