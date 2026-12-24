package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"runtime/debug"
	"strings"
	"sync"
	"time"

	"github.com/mynet-club/mynet_agent/mynet"
	"github.com/mynet-club/mynet_agent/mynetd"
	"github.com/mynet-club/mynet_agent/mynetd/bundle"
	"github.com/mynet-club/mynet_agent/mynetd/embedded"
	"github.com/mynet-club/mynet_agent/mynetd/localapi"
	"github.com/mynet-club/mynet_agent/shared/config"
	"github.com/mynet-club/mynet_agent/shared/creds"
	"github.com/mynet-club/mynet_agent/shared/domain"
	"github.com/mynet-club/mynet_agent/shared/logger"
	"github.com/mynet-club/mynet_agent/shared/proxysync"
)

var (
	hex64Re = regexp.MustCompile(`[0-9a-fA-F]{64}`)
)

type mobileAgent struct {
	life           sync.Mutex
	mu             sync.Mutex
	started        bool
	homeDir        string
	api            *localapi.Server
	handoffEnabled bool
	yieldBy        time.Time
	apiMu          sync.Mutex
	background     bool
	localAPIListen string // empty uses the production loopback address
	tasks          *embedded.Tasks
	cliMu          sync.Mutex
	control        embedded.Runtime
	releaseControl func()
}

var globalAgent = &mobileAgent{}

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
	return bundle.WriteAtomic(filepath.Join(confDir, "gateways.json"), append(body, '\n'), 0o644)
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
	if len(args) > 0 {
		switch args[0] {
		case "auth", "node", "setup", "config":
			if len(args) > 1 && (args[1] == "login" || args[1] == "logout" || args[1] == "claim" || args[1] == "use" || args[0] == "setup") {
				out, stderr, rc, _ := a.changeIdentity(args, "")
				return out, stderr, rc
			}
		}
	}
	return a.execute(args)
}

func (a *mobileAgent) changeIdentity(args []string, gateway string) (out, stderr string, rc int, generation uint64) {
	generation, err := a.change(func() error {
		if gateway != "" {
			if e := writeGatewaysJSON(a.homeDir, []string{gateway}); e != nil {
				return e
			}
		}
		out, stderr, rc = a.execute(args)
		return nil
	})
	if err != nil {
		return "", err.Error(), 1, 0
	}
	return
}

func (a *mobileAgent) execute(args []string) (string, string, int) {

	// Intercept OS proxy apply on iOS: materialize proxy.conf for libgnb_ios.a hot-reload
	if len(args) > 1 && args[0] == "proxy" && args[1] == "apply" {
		if err := writeIOSProxyConf(); err != nil {
			return "", err.Error() + "\n", 1
		}
		return "ios proxy.conf updated for libgnb_ios.a\n", "", 0
	}
	// Intercept OS service commands on iOS (VPN lifecycle is owned by PacketTunnel extension)
	if len(args) > 0 && args[0] == "service" {
		st := a.control.Status().VPN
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
	a.life.Lock()
	defer a.life.Unlock()
	a.mu.Lock()
	err := a.startLocked(homeDir, defaultGateway, deviceName)
	a.mu.Unlock()
	if err == nil {
		a.reconcileLocalAPI()
	}
	return err
}

func (a *mobileAgent) startLocked(homeDir, defaultGateway, deviceName string) error {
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

	a.homeDir = homeDir
	if err := a.seedHost(defaultGateway); err != nil {
		return err
	}
	if isAppExtensionProcess() {
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		release, err := a.lockFile(ctx, "tunnel.control")
		if err != nil {
			return err
		}
		a.releaseControl = release
	}
	if err := a.control.Start(embedded.Config{EnterControl: controlHandoff(homeDir, isAppExtensionProcess()), Shared: func() (embedded.SharedState, error) { return sharedState(homeDir, isAppExtensionProcess()) }, DeviceName: deviceName, Platform: "ios", Interface: "tun0", LockProjection: a.lockProjection, Apply: func() error {
		a.cliMu.Lock()
		defer a.cliMu.Unlock()
		return mynet.ApplyFromActive(false)
	}}); err != nil {
		a.dropControl()
		return err
	}
	globalSmartDNS.InitFromHome(homeDir)
	a.tasks = embedded.NewTasks()
	a.started = true
	if !isAppExtensionProcess() {
		a.handoffEnabled = a.openHandoff()
	}
	a.tasks.Go(a.watchLocalAPI)
	return nil
}

func (a *mobileAgent) seedHost(defaultGateway string) error {
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	unlock, err := a.lockProjection(ctx)
	if err != nil {
		return err
	}
	defer unlock()
	homeDir := a.homeDir
	_ = writeIOSProxyConf()

	// Seed gateways.json if absent and caller supplied a default gateway；
	// 存量文件也过一遍归一（旧版存的是 relay 基址，拨号需要 WS 拨号 URL）。
	gwPath := filepath.Join(homeDir, "conf", "gateways.json")
	if _, err := os.Stat(gwPath); os.IsNotExist(err) && strings.TrimSpace(defaultGateway) != "" {
		return writeGatewaysJSON(homeDir, strings.Split(defaultGateway, ","))
	} else if raw, err := os.ReadFile(gwPath); err == nil {
		var list []string
		if json.Unmarshal(raw, &list) == nil {
			return writeGatewaysJSON(homeDir, list)
		}
	}

	return nil
}

func (a *mobileAgent) newLocalAPIServer() *localapi.Server {
	addr := a.localAPIListen
	if addr == "" {
		addr = mynetd.DefaultLocalAPI
	}
	api := localapi.NewServer(localapi.Config{
		Listen: addr,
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
		_, err := a.change(func() error {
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
		})
		return err
	}
	api.GatewayStatus = func() map[string]any {
		st := a.control.Status()
		return map[string]any{"connected": st.Connected, "gateway": st.Gateway, "last_error": st.LastError}
	}
	return api
}

// The app must relinquish its listening socket before suspension. A TCP
// handshake to a suspended process says nothing about HTTP availability.
func (a *mobileAgent) setBackground(background bool) {
	a.mu.Lock()
	a.background = background
	a.mu.Unlock()
	a.reconcileLocalAPI()
}

// The tunnel already holds tunnel.control throughout its lifetime. The app
// follows that lock even when it has no signed-in control session.
func (a *mobileAgent) reconcileLocalAPI() {
	a.apiMu.Lock()
	defer a.apiMu.Unlock()
	a.mu.Lock()
	want := a.started && !a.background
	home := a.homeDir
	enabled := a.handoffEnabled
	a.mu.Unlock()
	if want && !isAppExtensionProcess() {
		passive, err := tunnelOwnsControl(home)
		// Let the extension request the existing accept queue before falling
		// back to close/rebind. Never delay a background or Stop notification.
		if err == nil && passive && enabled && a.api != nil {
			if a.yieldBy.IsZero() {
				a.yieldBy = time.Now().Add(handoffTimeout)
			}
			if time.Now().Before(a.yieldBy) {
				return
			}
		}
		want = err == nil && !passive
	}
	a.yieldBy = time.Time{}
	if !want {
		if a.api != nil {
			_ = a.api.Close()
			a.api = nil
		}
		return
	}
	if a.api == nil {
		if isAppExtensionProcess() {
			if c, err := dialHandoff(home, 'T'); err == nil {
				a.adoptListener(c)
				_ = c.Close()
				if a.api != nil {
					return
				}
			}
		}
		next := a.newLocalAPIServer()
		if err := next.Start(); err == nil {
			a.api = next
		}
	}
}

func (a *mobileAgent) watchLocalAPI(ctx context.Context) {
	// Retry promptly during handoff. Once bound the extension holds the
	// exclusive lock until Stop, so it needs no further polling.
	timer := time.NewTimer(150 * time.Millisecond)
	defer timer.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-timer.C:
			a.reconcileLocalAPI()
			a.apiMu.Lock()
			bound := a.api != nil
			a.apiMu.Unlock()
			if isAppExtensionProcess() && bound {
				return
			}
			delay := 500 * time.Millisecond
			if isAppExtensionProcess() {
				delay = 200 * time.Millisecond
			}
			timer.Reset(delay)
		}
	}
}

func (a *mobileAgent) isStarted() bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.started
}

func (a *mobileAgent) Stop() {
	a.life.Lock()
	defer a.life.Unlock()
	a.mu.Lock()
	if !a.started {
		a.mu.Unlock()
		return
	}
	a.started = false
	tasks := a.tasks
	a.tasks = nil
	a.mu.Unlock()
	tasks.Stop()
	a.control.Stop()
	if isAppExtensionProcess() {
		a.apiMu.Lock()
		if a.api != nil {
			if c, err := dialHandoff(a.homeDir, 'B'); err == nil {
				_ = sendListener(c, a.api, func() { a.api = nil; a.dropControl() })
				_ = c.Close()
			}
		}
		a.apiMu.Unlock()
	}
	a.reconcileLocalAPI()
	a.dropControl()
	globalSmartDNS.Stop()
}

func (a *mobileAgent) syncBundleNow(ctx context.Context, force bool) (string, string, bool, error) {
	n, dir, updated, err := a.control.Sync(ctx, force)
	if errors.Is(err, embedded.ErrInactive) {
		return "", "", false, fmt.Errorf("尚未绑定设备或节点会话已切换")
	}
	return n, dir, updated, err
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

func (a *mobileAgent) dropControl() {
	if a.releaseControl != nil {
		a.releaseControl()
		a.releaseControl = nil
	}
}
