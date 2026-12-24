package main

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"runtime/debug"
	"strings"
	"sync"
	"time"

	"github.com/mynet-club/mynet_agent/mynet"
	"github.com/mynet-club/mynet_agent/mynetd"
	"github.com/mynet-club/mynet_agent/mynetd/embedded"
	"github.com/mynet-club/mynet_agent/mynetd/localapi"
	"github.com/mynet-club/mynet_agent/shared/config"
	"github.com/mynet-club/mynet_agent/shared/creds"
	"github.com/mynet-club/mynet_agent/shared/logger"
	"github.com/mynet-club/mynet_agent/shared/proxysync"
	"github.com/mynet-club/mynet_agent/shared/utils"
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
	return embedded.WriteGateways(home, gateways, canonicalGatewayURL)
}

func writeIOSProxyConf() error {
	return embedded.MaterializeActiveProxy(
		func(nodeID string) (string, error) { return utils.NodeRuntimeDir(utils.NodeFormOnline, nodeID) },
		mynet.ApplyMobileProxyConfig,
	)
}

func (a *mobileAgent) runMynet(args []string) (string, string, int) {
	return embedded.RunCommand(args, a.execute, a.changeIdentity)
}

func (a *mobileAgent) changeIdentity(args []string, gateway string) (out, stderr string, rc int, generation uint64) {
	return embedded.ChangeIdentity(args, gateway, a.change, func(g string) error { return writeGatewaysJSON(a.homeDir, []string{g}) }, a.execute)
}

func (a *mobileAgent) execute(args []string) (string, string, int) {
	return embedded.ExecuteCLI(args, &a.cliMu, func() bool { return a.control.Status().VPN.Running }, embedded.MobileCLIOptions{
		PlatformLabel:    "ios",
		VPNManagerName:   "PacketTunnel extension",
		ProxyUpdatedNote: "ios proxy.conf updated for libgnb_ios.a\n",
		ApplyProxy:       writeIOSProxyConf,
		RunCLI:           mynet.Run,
	})
}

func (a *mobileAgent) opsForLocalAPI(args []string) (any, error) {
	return embedded.CommandResult(args, a.runMynet)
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
	config.MigrateLegacyModeFile(homeDir)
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
	return embedded.SeedGateways(homeDir, defaultGateway, canonicalGatewayURL)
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
	api.ProxySyncPlugin = proxysync.SyncPluginProxyFromPolicy
	api.ProxyPluginExits = proxysync.PluginExits
	api.SaveLoginSession = func(sess localapi.LoginSession) error {
		_, err := a.change(func() error {
			return creds.SaveCredential(&sess)
		})
		return err
	}
	api.GatewayStatus = func() map[string]any {
		return embedded.GatewayStatusMap(a.control.Status())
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

func (a *mobileAgent) dropControl() {
	if a.releaseControl != nil {
		a.releaseControl()
		a.releaseControl = nil
	}
}
