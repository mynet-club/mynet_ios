package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"encoding/json"
	"strings"
	"unsafe"

	"github.com/mynet-club/mynet_agent/mynet"
	"github.com/mynet-club/mynet_agent/mynetd"
	"github.com/mynet-club/mynet_agent/mynetd/embedded"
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

//export MynetAgentSetBackground
func MynetAgentSetBackground(background C.int) {
	globalAgent.setBackground(background != 0)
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
	if _, err := globalAgent.change(func() error { return writeGatewaysJSON(home, []string{norm}) }); err != nil {
		return errResp(err.Error())
	}

	return toCJSON(map[string]any{"ok": true, "gateway": norm})
}

//export MynetAgentLogin
func MynetAgentLogin(emailC, passwordC, tenantC *C.char) *C.char {
	return toCJSON(embedded.Login(C.GoString(emailC), C.GoString(passwordC), C.GoString(tenantC), globalAgent.runMynet))
}

//export MynetAgentLogout
func MynetAgentLogout() *C.char {
	return toCJSON(embedded.Logout(globalAgent.runMynet))
}

//export MynetAgentListNodes
func MynetAgentListNodes() *C.char {
	return toCJSON(embedded.ListNodes())
}

//export MynetAgentClaimNode
func MynetAgentClaimNode(nodeIDC *C.char) *C.char {
	return toCJSON(globalAgent.control.ClaimNode(C.GoString(nodeIDC), globalAgent.changeIdentity))
}

// MynetAgentClaimProbe 在**不消费 token**的前提下回答：这个载荷要绑定哪个节点、本机是否已有它的密钥。
// UI 拿到 has_local_key=true 时让用户选择复用或确认重建。
//
//export MynetAgentClaimProbe
func MynetAgentClaimProbe(rawInputC *C.char) *C.char {
	return toCJSON(embedded.ClaimProbe(C.GoString(rawInputC), canonicalGatewayURL, mynet.LocalNodeKeyPath))
}

// MynetAgentClaimToken 零登录认领：本机已有该设备时**不会覆盖**，而是返回 needs_confirm。
//
//export MynetAgentClaimToken
func MynetAgentClaimToken(rawInputC *C.char) *C.char {
	return doClaimToken(C.GoString(rawInputC), false, false)
}

// MynetAgentClaimTokenForce 用户在确认框里选择「重建密钥」后调用。
//
//export MynetAgentClaimTokenForce
func MynetAgentClaimTokenForce(rawInputC *C.char) *C.char {
	return doClaimToken(C.GoString(rawInputC), true, false)
}

//export MynetAgentClaimTokenReuse
func MynetAgentClaimTokenReuse(rawInputC *C.char) *C.char {
	return doClaimToken(C.GoString(rawInputC), false, true)
}

func doClaimToken(raw string, rebuildKeys, reuseKeys bool) *C.char {
	return toCJSON(globalAgent.control.ClaimToken(raw, rebuildKeys, reuseKeys, canonicalGatewayURL, globalAgent.changeIdentity))
}

//export MynetAgentSyncBundle
func MynetAgentSyncBundle(forceC C.int) *C.char {
	return toCJSON(globalAgent.control.SyncResult(forceC != 0))
}

//export MynetAgentNetworkRebound
func MynetAgentNetworkRebound(generation C.longlong) {
	globalAgent.control.NetworkRebound(uint64(generation))
}

//export MynetAgentUpdateVpnStatsV2
func MynetAgentUpdateVpnStatsV2(generation C.longlong, runningC C.int, localIPC *C.char, peersOnlineC, peersTotalC C.int, rxBytesC, txBytesC C.longlong) {
	rx := uint64(0)
	if rxBytesC > 0 {
		rx = uint64(rxBytesC)
	}
	tx := uint64(0)
	if txBytesC > 0 {
		tx = uint64(txBytesC)
	}
	globalAgent.control.UpdateVPN(uint64(generation), embedded.VPNStats{Running: runningC != 0, LocalIP: strings.TrimSpace(C.GoString(localIPC)), PeersOnline: int(peersOnlineC), PeersTotal: int(peersTotalC), RxBytes: rx, TxBytes: tx})

}

//export MynetAgentGetState
func MynetAgentGetState() *C.char {
	return toCJSON(globalAgent.control.StateWithObservation(globalAgent.isStarted(), mynet.MobileObservedIP))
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
	resetDirectDNS()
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
