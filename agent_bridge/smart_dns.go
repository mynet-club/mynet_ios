package main

import (
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

const proxyDomainsURL = "https://ctl.mynet.club/d/plugins/mp/proxy-domains.txt"

var fallbackProxyDomains = []string{
	"google.com", "google", "google.cn", "g.cn", "goog", "pki.goog", "1e100.net",
	"googleapis.com", "gstatic.com", "googleusercontent.com", "googlevideo.com",
	"gmail.com", "googlemail.com", "gvt1.com", "gvt2.com", "gvt3.com", "android.com",
	"googlesource.com", "appspot.com", "recaptcha.net", "withgoogle.com", "googlezip.net",
	"firebaseio.com", "app-measurement.com", "googleadservices.com", "googletagmanager.com",
	"googlesyndication.com", "doubleclick.net", "google-analytics.com",
	"youtube.com", "youtu.be", "yt.be", "youtube-nocookie.com", "ytimg.com", "ggpht.com", "xn--ngstr-lra8j.com",
	"github.com", "githubusercontent.com", "githubassets.com",
	"openai.com", "chatgpt.com", "oaistatic.com", "oaiusercontent.com",
	"anthropic.com", "claude.ai",
	"x.com", "twitter.com", "twimg.com", "t.co",
	"facebook.com", "fbcdn.net", "instagram.com", "whatsapp.com",
	"telegram.org", "t.me", "tdesktop.com",
	"wikipedia.org", "wikimedia.org", "reddit.com", "redd.it",
	"discord.com", "discordapp.com", "cloudflare.com", "1.1.1.1",
	"netflix.com", "nflxvideo.net", "spotify.com", "twitch.tv",
	"docker.com", "docker.io", "npmjs.org", "pypi.org", "golang.org", "pkg.go.dev",
	"medium.com", "substack.com", "huggingface.co", "arxiv.org",
}

type smartDNSMatcher struct {
	mu                 sync.RWMutex
	refreshOnce        sync.Once
	homeDir            string
	domains            map[string]struct{}
	customProxyDomains map[string]struct{}
	directDomains      map[string]struct{}
}

var globalSmartDNS = &smartDNSMatcher{
	domains:            make(map[string]struct{}, 2048),
	customProxyDomains: make(map[string]struct{}),
	directDomains:      make(map[string]struct{}),
}

func init() {
	globalSmartDNS.loadBaseline(fallbackProxyDomains)
}

func parseDomainLines(list []string) map[string]struct{} {
	out := make(map[string]struct{}, len(list))
	for _, raw := range list {
		d := strings.TrimSpace(strings.ToLower(raw))
		if idx := strings.IndexByte(d, '#'); idx >= 0 {
			d = strings.TrimSpace(d[:idx])
		}
		d = strings.TrimPrefix(d, "*.")
		d = strings.TrimPrefix(d, ".")
		d = strings.TrimSuffix(d, ".")
		if d != "" {
			out[d] = struct{}{}
		}
	}
	return out
}

func (m *smartDNSMatcher) loadBaseline(list []string) {
	next := parseDomainLines(list)
	for _, d := range fallbackProxyDomains {
		next[d] = struct{}{}
	}
	m.mu.Lock()
	m.domains = next
	m.mu.Unlock()
}

func (m *smartDNSMatcher) InitFromHome(homeDir string) {
	if homeDir == "" {
		return
	}
	m.mu.Lock()
	m.homeDir = homeDir
	m.mu.Unlock()

	cachePath := filepath.Join(homeDir, "var", "proxy", "proxy-domains.txt")
	if raw, err := os.ReadFile(cachePath); err == nil && len(raw) > 64 {
		m.loadBaseline(strings.Split(string(raw), "\n"))
	}
	m.ReloadCustom()
	m.refreshOnce.Do(func() {
		go m.refreshLoop(cachePath)
	})
}

func (m *smartDNSMatcher) ReloadCustom() (customProxyCount, customDirectCount, baselineCount int) {
	m.mu.RLock()
	home := m.homeDir
	m.mu.RUnlock()

	var proxySet, directSet map[string]struct{}
	if home != "" {
		if raw, err := os.ReadFile(filepath.Join(home, "conf", "local", "custom_proxy_domains.txt")); err == nil {
			proxySet = parseDomainLines(strings.Split(string(raw), "\n"))
		}
		if raw, err := os.ReadFile(filepath.Join(home, "conf", "local", "custom_direct_domains.txt")); err == nil {
			directSet = parseDomainLines(strings.Split(string(raw), "\n"))
		}
	}
	if proxySet == nil {
		proxySet = make(map[string]struct{})
	}
	if directSet == nil {
		directSet = make(map[string]struct{})
	}

	m.mu.Lock()
	m.customProxyDomains = proxySet
	m.directDomains = directSet
	customProxyCount = len(m.customProxyDomains)
	customDirectCount = len(m.directDomains)
	baselineCount = len(m.domains)
	m.mu.Unlock()
	return
}

func (m *smartDNSMatcher) refreshLoop(cachePath string) {
	for {
		if st, err := os.Stat(cachePath); err != nil || time.Since(st.ModTime()) > 12*time.Hour {
			_, _ = m.fetchAndSave(cachePath)
		}
		time.Sleep(6 * time.Hour)
	}
}

func (m *smartDNSMatcher) RefreshBaselineNow() (int, error) {
	m.mu.RLock()
	home := m.homeDir
	m.mu.RUnlock()
	if home == "" {
		return 0, fmt.Errorf("agent not started")
	}
	return m.fetchAndSave(filepath.Join(home, "var", "proxy", "proxy-domains.txt"))
}

func (m *smartDNSMatcher) fetchAndSave(cachePath string) (int, error) {
	client := &http.Client{Timeout: 12 * time.Second}
	resp, err := client.Get(proxyDomainsURL)
	if err != nil {
		return 0, err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return 0, fmt.Errorf("HTTP %d", resp.StatusCode)
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, 2*1024*1024))
	if err != nil {
		return 0, err
	}
	lines := strings.Split(string(body), "\n")
	if len(lines) < 20 {
		return 0, fmt.Errorf("proxy-domains.txt too short (%d lines)", len(lines))
	}
	_ = os.MkdirAll(filepath.Dir(cachePath), 0o700)
	if err := os.WriteFile(cachePath, body, 0o644); err != nil {
		return 0, err
	}
	m.loadBaseline(lines)
	m.mu.RLock()
	n := len(m.domains)
	m.mu.RUnlock()
	return n, nil
}

func matchDomainSuffix(name string, set map[string]struct{}) bool {
	if len(set) == 0 {
		return false
	}
	cur := name
	for {
		if _, ok := set[cur]; ok {
			return true
		}
		dot := strings.IndexByte(cur, '.')
		if dot < 0 || dot == len(cur)-1 {
			break
		}
		cur = cur[dot+1:]
	}
	return false
}

func (m *smartDNSMatcher) ShouldProxy(qname string) bool {
	name := strings.TrimSpace(strings.ToLower(qname))
	name = strings.TrimSuffix(name, ".")
	if name == "" {
		return false
	}
	m.mu.RLock()
	defer m.mu.RUnlock()

	if matchDomainSuffix(name, m.directDomains) {
		return false
	}
	if matchDomainSuffix(name, m.customProxyDomains) {
		return true
	}
	return matchDomainSuffix(name, m.domains)
}

// queryDomesticDNS sends a raw DNS UDP packet directly to domestic clean resolvers
// (223.5.5.5 primary, 119.29.29.29 fallback). In the iOS extension these sockets
// bypass the NEPacketTunnel TUN automatically (extension-owned sockets are not routed).
func queryDomesticDNS(req []byte) ([]byte, error) {
	upstreams := []string{"223.5.5.5:53", "119.29.29.29:53"}
	var lastErr error
	for _, up := range upstreams {
		conn, err := net.DialTimeout("udp4", up, 1200*time.Millisecond)
		if err != nil {
			lastErr = err
			continue
		}
		_ = conn.SetDeadline(time.Now().Add(1500 * time.Millisecond))
		if _, err := conn.Write(req); err != nil {
			lastErr = err
			_ = conn.Close()
			continue
		}
		buf := make([]byte, 2048)
		n, err := conn.Read(buf)
		_ = conn.Close()
		if err == nil && n > 12 {
			return buf[:n], nil
		}
		lastErr = err
	}
	return nil, lastErr
}
