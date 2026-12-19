package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"runtime/debug"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/mynet-club/mynet_agent/mynet"
	"github.com/mynet-club/mynet_agent/mynetd"
	"github.com/mynet-club/mynet_agent/mynetd/commands"
	"github.com/mynet-club/mynet_agent/mynetd/localapi"
	"github.com/mynet-club/mynet_agent/mynetd/transport"
	"github.com/mynet-club/mynet_agent/shared/config"
	"github.com/mynet-club/mynet_agent/shared/creds"
	"github.com/mynet-club/mynet_agent/shared/domain"
	"github.com/mynet-club/mynet_agent/shared/logger"
	"github.com/mynet-club/mynet_agent/shared/proxysync"
	"github.com/mynet-club/mynet_agent/shared/utils"
)

var (
	hex64Re = regexp.MustCompile(`[0-9a-fA-F]{64}`)
)

type mobileAgent struct {
	mu      sync.Mutex
	started bool
	homeDir string
	devName string

	ctx    context.Context
	cancel context.CancelFunc
	api    *localapi.Server
	httpC  *nodeHTTPClient

	cliMu    sync.Mutex
	reloadCh chan struct{}

	// Runtime state (guarded by stateMu)
	stateMu         sync.RWMutex
	wsConnected     bool
	wsGateway       string
	lastErr         string
	lastHeartbeatAt int64
	heartbeatOK     bool
	observedIP      string
	deviceReported  string // nodeID whose deviceinfo was reported
	bundleRev       atomic.Int64

	statsMu sync.RWMutex
	stats   vpnStatsSnapshot
}

var globalAgent = &mobileAgent{}

func (a *mobileAgent) setError(err error) {
	a.stateMu.Lock()
	defer a.stateMu.Unlock()
	if err == nil {
		a.lastErr = ""
	} else {
		a.lastErr = err.Error()
	}
}

func writeGatewaysJSON(home string, gateways []string) error {
	confDir := filepath.Join(home, "conf")
	if err := os.MkdirAll(confDir, 0o700); err != nil {
		return err
	}
	var cleaned []string
	for _, g := range gateways {
		if norm := canonicalGatewayURL(g); norm != "" {
			cleaned = append(cleaned, norm)
		}
	}
	body, err := json.MarshalIndent(cleaned, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(confDir, "gateways.json"), append(body, '\n'), 0o644)
}

func writeIOSProxyConf() error {
	_, _, nodeID := readActiveMode()
	if nodeID == "" {
		return nil
	}
	confDir := resolveNodeConfDir(nodeID)
	if confDir == "" {
		return fmt.Errorf("no active node conf dir")
	}
	pc, err := proxysync.LoadPluginProxyConfig()
	if err != nil {
		// No plugin proxy config yet -> write proxy off cleanly
		_, _, werr := mynet.ApplyProxyToGnb(confDir, nil, false)
		return werr
	}
	written, warn, werr := mynet.ApplyProxyToGnb(confDir, pc, false)
	if werr != nil {
		return werr
	}
	if !written && warn != "" {
		return fmt.Errorf("%s", warn)
	}
	return nil
}

func (a *mobileAgent) runMynet(args []string) (string, string, int) {
	// Intercept OS proxy apply on iOS: materialize proxy.conf for libgnb_ios.a hot-reload
	if len(args) > 1 && args[0] == "proxy" && args[1] == "apply" {
		if err := writeIOSProxyConf(); err != nil {
			return "", err.Error() + "\n", 1
		}
		return "ios proxy.conf updated for libgnb_ios.a\n", "", 0
	}
	// Intercept OS service commands on iOS (VPN lifecycle is owned by PacketTunnel extension)
	if len(args) > 0 && args[0] == "service" {
		st := a.getVpnStats()
		if len(args) > 1 && args[1] == "status" {
			if st.Running {
				return "running\n", "", 0
			}
			return "stopped\n", "", 3
		}
		return "ios vpn managed by PacketTunnel extension\n", "", 0
	}

	a.cliMu.Lock()
	defer a.cliMu.Unlock()

	origOut := os.Stdout
	origErr := os.Stderr
	rOut, wOut, err1 := os.Pipe()
	rErr, wErr, err2 := os.Pipe()
	if err1 != nil || err2 != nil {
		rc := mynet.Run(args)
		return "", "", rc
	}
	os.Stdout = wOut
	os.Stderr = wErr

	var outBuf, errBuf bytes.Buffer
	var wg sync.WaitGroup
	wg.Add(2)
	go func() {
		defer wg.Done()
		_, _ = io.Copy(&outBuf, rOut)
	}()
	go func() {
		defer wg.Done()
		_, _ = io.Copy(&errBuf, rErr)
	}()

	rc := mynet.Run(args)

	_ = wOut.Close()
	_ = wErr.Close()
	os.Stdout = origOut
	os.Stderr = origErr
	wg.Wait()
	_ = rOut.Close()
	_ = rErr.Close()

	return outBuf.String(), errBuf.String(), rc
}

func (a *mobileAgent) opsForLocalAPI(args []string) (any, error) {
	stdout, stderr, rc := a.runMynet(args)
	res := map[string]any{
		"ok":        rc == 0,
		"exit_code": rc,
		"stdout":    stdout,
		"stderr":    stderr,
	}
	if rc != 0 {
		msg := strings.TrimSpace(stderr)
		if msg == "" {
			msg = strings.TrimSpace(stdout)
		}
		if msg == "" {
			msg = fmt.Sprintf("mynet %v exited %d", args, rc)
		}
		return res, fmt.Errorf("%s", msg)
	}
	return res, nil
}

func isAppExtensionProcess() bool {
	return len(os.Args) > 0 && strings.Contains(os.Args[0], ".appex/")
}

func (a *mobileAgent) Start(homeDir, defaultGateway, deviceName string) error {
	a.mu.Lock()
	defer a.mu.Unlock()

	if a.started {
		return nil
	}
	if isAppExtensionProcess() {
		// Network Extension 进程受 iOS 50 MiB Jetsam 硬限约束，限制 Go 堆上限并收紧 GC 周期。
		debug.SetMemoryLimit(14 << 20)
		debug.SetGCPercent(50)
	}
	if homeDir == "" {
		return fmt.Errorf("homeDir is required")
	}
	for _, sub := range []string{"conf", "var", "logs"} {
		if err := os.MkdirAll(filepath.Join(homeDir, sub), 0o700); err != nil {
			return fmt.Errorf("mkdir %s: %w", sub, err)
		}
	}
	_ = os.Setenv("MYNET_HOME", homeDir)
	_ = logger.InitFromEnv()
	mynet.GNBProxySupported = func() (bool, string) {
		return true, "embedded libgnb_ios.a (p2-route-proxy)"
	}
	globalSmartDNS.InitFromHome(homeDir)
	_ = writeIOSProxyConf()

	// Seed gateways.json if absent and caller supplied a default gateway；
	// 存量文件也过一遍归一（旧版存的是 relay 基址，拨号需要 WS 拨号 URL）。
	gwPath := filepath.Join(homeDir, "conf", "gateways.json")
	if _, err := os.Stat(gwPath); os.IsNotExist(err) && strings.TrimSpace(defaultGateway) != "" {
		_ = writeGatewaysJSON(homeDir, strings.Split(defaultGateway, ","))
	} else if raw, err := os.ReadFile(gwPath); err == nil {
		var list []string
		if json.Unmarshal(raw, &list) == nil {
			_ = writeGatewaysJSON(homeDir, list)
		}
	}

	ctx, cancel := context.WithCancel(context.Background())
	a.ctx = ctx
	a.cancel = cancel
	a.homeDir = homeDir
	a.devName = deviceName
	a.httpC = newNodeHTTPClient()
	a.reloadCh = make(chan struct{}, 4)

	a.startLocalAPI(ctx)
	a.started = true

	go a.supervisorLoop(ctx)
	return nil
}

func (a *mobileAgent) newLocalAPIServer() *localapi.Server {
	api := localapi.NewServer(localapi.Config{
		Listen: mynetd.DefaultLocalAPI,
	})
	api.Ops = a.opsForLocalAPI
	api.DeviceFingerprint = creds.DeviceFingerprint
	api.ProxyLoad = config.LoadProxyIntent
	api.ProxySave = config.SaveProxyIntent
	api.ProxySyncPlugin = func(p *domain.ProxyPolicy) error {
		return proxysync.SyncPluginProxyFromPolicy(p)
	}
	api.ProxyPluginExits = func() ([]domain.ProxyExit, int, error) {
		pc, err := proxysync.LoadPluginProxyConfig()
		if err != nil {
			return nil, 0, err
		}
		return pc.Exits, pc.MaxExits, nil
	}
	api.SaveLoginSession = func(sess localapi.LoginSession) error {
		return creds.SaveCredential(&creds.Credential{
			UserID:            sess.UserID,
			UserEmail:         sess.UserEmail,
			Token:             sess.Token,
			RefreshToken:      sess.RefreshToken,
			MachineID:         sess.MachineID,
			DeviceFingerprint: sess.DeviceFingerprint,
			TenantID:          sess.TenantID,
			CreatedAt:         sess.CreatedAt,
			AuthExpiresAt:     sess.AuthExpiresAt,
			RefreshExpiresAt:  sess.RefreshExpiresAt,
		})
	}
	api.GatewayStatus = func() map[string]any {
		a.stateMu.RLock()
		defer a.stateMu.RUnlock()
		return map[string]any{
			"connected":  a.wsConnected,
			"gateway":    a.wsGateway,
			"last_error": a.lastErr,
		}
	}
	return api
}

// startLocalAPI / 启动本进程的 localapi。App 与 PacketTunnel 扩展运行各自独立的
// Go runtime，同一时刻只有一个能占用 127.0.0.1:8096；若被另一方占用，则在后台
// 周期重试，待对方释放后接管，避免扩展停止后 App 侧 localapi 永久不可用。
func canBindLocalAPI(addr string) bool {
	ln, err := net.Listen("tcp", addr)
	if err != nil {
		return false
	}
	_ = ln.Close()
	return true
}

func (a *mobileAgent) startLocalAPI(ctx context.Context) {
	if canBindLocalAPI(mynetd.DefaultLocalAPI) {
		api := a.newLocalAPIServer()
		if err := api.Start(); err == nil {
			a.api = api
			return
		}
	}

	interval := 3 * time.Second
	if isAppExtensionProcess() {
		interval = 10 * time.Second
	}

	go func() {
		ticker := time.NewTicker(interval)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				if !canBindLocalAPI(mynetd.DefaultLocalAPI) {
					continue
				}
				next := a.newLocalAPIServer()
				if err := next.Start(); err != nil {
					continue
				}
				select {
				case <-ctx.Done():
					_ = next.Close()
					return
				default:
				}
				a.mu.Lock()
				if a.started {
					a.api = next
					a.mu.Unlock()
					return
				}
				a.mu.Unlock()
				_ = next.Close()
				return
			}
		}
	}()
}

func (a *mobileAgent) isStarted() bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.started
}

func (a *mobileAgent) Stop() {
	a.mu.Lock()
	defer a.mu.Unlock()
	if !a.started {
		return
	}
	a.started = false
	if a.cancel != nil {
		a.cancel()
	}
	if a.api != nil {
		_ = a.api.Close()
		a.api = nil
	}
}

func (a *mobileAgent) triggerReload() {
	a.mu.Lock()
	ch := a.reloadCh
	a.mu.Unlock()
	if ch == nil {
		return
	}
	select {
	case ch <- struct{}{}:
	default:
	}
}

func (a *mobileAgent) currentGateways() []string {
	gl, _, err := utils.ResolveGateways()
	if err != nil {
		return nil
	}
	return gl
}

func (a *mobileAgent) syncBundleNow(ctx context.Context, force bool) (nodeID, confDir string, updated bool, err error) {
	gateways := a.currentGateways()
	if len(gateways) == 0 {
		return "", "", false, fmt.Errorf("未配置网关地址")
	}
	id, err := loadNodeIdentity()
	if err != nil {
		if errors.Is(err, os.ErrNotExist) || strings.Contains(err.Error(), "no such file") || strings.Contains(err.Error(), "active node_id missing") {
			return "", "", false, fmt.Errorf("尚未绑定设备，请先扫码或登录认领")
		}
		return "", "", false, err
	}
	updated, err = a.httpC.fetchBundle(ctx, id, gateways, force)
	if err != nil {
		return id.nodeID, "", false, err
	}
	confDir = resolveNodeConfDir(id.nodeID)
	needApply := updated
	if !needApply && confDir != "" {
		if _, serr := os.Stat(filepath.Join(confDir, "node.conf")); serr != nil {
			needApply = true
		}
	}
	if needApply {
		_, stderr, rc := a.runMynet([]string{"apply", "--active"})
		if rc != 0 {
			return id.nodeID, confDir, updated, fmt.Errorf("mynet apply --active failed (%d): %s", rc, strings.TrimSpace(stderr))
		}
		a.bundleRev.Add(1)
	}
	confDir = resolveNodeConfDir(id.nodeID)
	return id.nodeID, confDir, updated, nil
}

func (a *mobileAgent) supervisorLoop(ctx context.Context) {
	hbTick := time.NewTicker(30 * time.Second)
	defer hbTick.Stop()

	var wsCancel context.CancelFunc
	var wsKey string

	stopWS := func() {
		if wsCancel != nil {
			wsCancel()
			wsCancel = nil
		}
		wsKey = ""
		a.stateMu.Lock()
		a.wsConnected = false
		a.stateMu.Unlock()
	}
	defer stopWS()

	ensureSession := func() {
		gateways := a.currentGateways()
		id, err := loadNodeIdentity()
		if err != nil || len(gateways) == 0 {
			stopWS()
			return
		}
		key := id.nodeID + "@" + strings.Join(gateways, ",")
		if key == wsKey && wsCancel != nil {
			return
		}
		stopWS()

		wsCtx, cancel := context.WithCancel(ctx)
		wsCancel = cancel
		wsKey = key

		cfg := transport.DefaultConfig()
		cfg.Gateways = gateways
		cfg.NodeID = id.nodeID

		handlers := transport.Handlers{
			OnConnect: func(cctx context.Context) {
				a.stateMu.Lock()
				a.wsConnected = true
				if len(gateways) > 0 {
					a.wsGateway = gateways[0]
				}
				a.lastErr = ""
				a.stateMu.Unlock()

				// Report deviceinfo once per node
				a.stateMu.RLock()
				reported := a.deviceReported == id.nodeID
				a.stateMu.RUnlock()
				if !reported {
					if rerr := a.httpC.reportDeviceInfo(cctx, id, gateways, a.devName); rerr == nil {
						a.stateMu.Lock()
						a.deviceReported = id.nodeID
						a.stateMu.Unlock()
					}
				}
				// Pull bundle on connect (ETag 304 if unchanged)
				_, _, _, _ = a.syncBundleNow(cctx, false)
				// Send an immediate heartbeat
				a.sendOneHeartbeat(cctx)
			},
			OnEvent: func(name string, _ map[string]string) {
				if name == "bundle_changed" || name == "config_changed" {
					go func() {
						bctx, bc := context.WithTimeout(ctx, 20*time.Second)
						defer bc()
						_, _, _, _ = a.syncBundleNow(bctx, false)
					}()
				}
			},
			OnCommand: func(_ context.Context, req commands.Request) commands.Result {
				return commands.Result{
					ID:    req.ID,
					Error: "ios mobile client handles tunnel lifecycle locally",
				}
			},
		}
		cli, cerr := transport.New(cfg, handlers, func(format string, args ...any) {
			logger.Info(fmt.Sprintf(format, args...))
		})
		if cerr != nil {
			a.setError(cerr)
			stopWS()
			return
		}
		go func() {
			runErr := cli.Run(wsCtx)
			a.stateMu.Lock()
			a.wsConnected = false
			a.stateMu.Unlock()
			if runErr != nil && wsCtx.Err() == nil {
				a.setError(fmt.Errorf("网关 WebSocket（wss）连接失败: %w", runErr))
			}
		}()
	}

	retryTick := time.NewTicker(5 * time.Second)
	defer retryTick.Stop()

	ensureSession()
	for {
		select {
		case <-ctx.Done():
			return
		case <-a.reloadCh:
			ensureSession()
			go func() {
				hctx, hc := context.WithTimeout(ctx, 10*time.Second)
				defer hc()
				a.sendOneHeartbeat(hctx)
			}()
		case <-retryTick.C:
			ensureSession()
		case <-hbTick.C:
			a.sendOneHeartbeat(ctx)
		}
	}
}

func (a *mobileAgent) sendOneHeartbeat(ctx context.Context) {
	gateways := a.currentGateways()
	if len(gateways) == 0 {
		return
	}
	id, err := loadNodeIdentity()
	if err != nil {
		return
	}
	a.stateMu.RLock()
	wanIP := a.observedIP
	a.stateMu.RUnlock()

	hctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	obs, err := a.httpC.sendHeartbeat(hctx, id, gateways, a.getVpnStats(), wanIP)
	a.stateMu.Lock()
	defer a.stateMu.Unlock()
	if err != nil {
		a.heartbeatOK = false
		a.lastErr = describeHeartbeatErr(err, a.wsConnected)
		return
	}
	a.heartbeatOK = true
	a.lastHeartbeatAt = time.Now().Unix()
	a.lastErr = ""
	if obs != "" {
		a.observedIP = obs
	}
}

// describeHeartbeatErr 把底层网络错误翻成 App 能直接展示的人话。
// 实测典型形态：当前 Wi-Fi 到网关的 TCP 443 不通 → context deadline exceeded，
// 而在蜂窝/其它网络下同一请求正常 —— 这不是登录态或密钥问题，说清楚可省一次误判。
func describeHeartbeatErr(err error, wsConnected bool) string {
	msg := strings.TrimSpace(err.Error())
	low := strings.ToLower(msg)
	if strings.Contains(low, "context deadline exceeded") || strings.Contains(low, "i/o timeout") || strings.Contains(low, "timeout") {
		if wsConnected {
			return "心跳上报超时：网关 WebSocket 已连但隧道内网络异常，稍后自动重试；" + msg
		}
		return "网关 WebSocket（wss）未连接，HTTP relay 兜底同样超时——当前网络到 gw.mynet.club:443 不可达；切换网络后会自动重连重试；" + msg
	}
	return msg
}

func (a *mobileAgent) updateVpnStats(running bool, localIP string, peersOnline, peersTotal int, rxBytes, txBytes uint64) {
	a.statsMu.Lock()
	prevRunning := a.stats.Running
	if running && !prevRunning {
		a.stats.StartedAt = time.Now().Unix()
	} else if !running {
		a.stats.StartedAt = 0
	}
	a.stats.Running = running
	a.stats.LocalIP = localIP
	a.stats.PeersOnline = peersOnline
	a.stats.PeersTotal = peersTotal
	a.stats.RxBytes = rxBytes
	a.stats.TxBytes = txBytes
	a.statsMu.Unlock()

	// Trigger immediate heartbeat on VPN state transition (start/stop)
	if running != prevRunning {
		a.mu.Lock()
		started := a.started
		ctx := a.ctx
		a.mu.Unlock()
		if started && ctx != nil {
			go a.sendOneHeartbeat(ctx)
		}
	}
}

func (a *mobileAgent) getVpnStats() vpnStatsSnapshot {
	a.statsMu.RLock()
	defer a.statsMu.RUnlock()
	return a.stats
}

// parseClaimInput extracts optional gateway URL, 64-hex claim token and node id from:
// - raw 64-char hex token
// - CLI snippet: `mynet node claim --token <64hex>`
// - QR URL: `https://<gw>/...?token=<64hex>` or `mynet://claim?gateway=<gw>&token=<64hex>`
func parseClaimInput(raw string) (gateway string, token string, nodeID string) {
	s := strings.TrimSpace(raw)
	if u, err := url.Parse(s); err == nil && (u.Scheme == "http" || u.Scheme == "https" || u.Scheme == "mynet") {
		q := u.Query()
		if gw := strings.TrimSpace(q.Get("gateway")); gw != "" {
			gateway = canonicalGatewayURL(gw)
		} else if gw := strings.TrimSpace(q.Get("gw")); gw != "" {
			gateway = canonicalGatewayURL(gw)
		} else if (u.Scheme == "http" || u.Scheme == "https") && u.Host != "" {
			gateway = canonicalGatewayURL(u.Scheme + "://" + u.Host)
		}
		for _, k := range []string{"token", "claim_token", "code"} {
			if v := strings.TrimSpace(q.Get(k)); len(v) == 64 && hex64Re.MatchString(v) {
				token = strings.ToLower(v)
				break
			}
		}
		// node=<id>：签发端把目标节点写进载荷，App 才能在消费 token 之前
		// 判断「本机是否已有该设备」并先问用户要不要重建密钥。
		if v := strings.TrimSpace(q.Get("node")); v != "" && isDigits(v) {
			nodeID = v
		}
	}
	if token == "" {
		if m := hex64Re.FindString(s); m != "" {
			token = strings.ToLower(m)
		}
	}
	return gateway, token, nodeID
}

// isDigits 判断节点 ID 是否为纯数字（后端路由只接受数字 ID）。
func isDigits(s string) bool {
	if s == "" {
		return false
	}
	for _, r := range s {
		if r < '0' || r > '9' {
			return false
		}
	}
	return true
}
