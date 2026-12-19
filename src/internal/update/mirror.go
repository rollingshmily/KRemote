// Copyright (c) 2026 rollingshmily
// SPDX-License-Identifier: AGPL-3.0-only

package update

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"
)

const (
	repoOwner  = "rollingshmily"
	repoName   = "Kremote"
	githubWeb  = "https://github.com/" + repoOwner + "/" + repoName
	githubRaw  = "https://raw.githubusercontent.com/" + repoOwner + "/" + repoName
	configFile = "update.json"
)

// Mirror describes a download route for public GitHub assets.
type Mirror struct {
	ID      string
	Name    string
	Prefix  string // Empty means official direct GitHub connection.
	WithAPI bool   // True if the route proxies api.github.com as JSON.
}

var DirectMirror = Mirror{
	ID:      "direct",
	Name:    "GitHub 官方直连",
	Prefix:  "",
	WithAPI: true,
}

// BuiltinMirrors lists verified HTTPS mirrors supporting raw files, releases,
// 302 asset redirects and HTTP 206 byte-range requests without HTML interstitials.
var BuiltinMirrors = []Mirror{
	{ID: "ghproxy_org", Name: "GHProxy 主线加速", Prefix: "https://gh-proxy.org/", WithAPI: true},
	{ID: "hk_ghproxy", Name: "GHProxy 香港加速", Prefix: "https://hk.gh-proxy.org/", WithAPI: true},
	{ID: "monlor", Name: "Monlor 镜像加速", Prefix: "https://gh.monlor.com/", WithAPI: false},
	{ID: "edgeone", Name: "EdgeOne 国内加速", Prefix: "https://edgeone.gh-proxy.org/", WithAPI: true},
	{ID: "ghproxy_com", Name: "GHProxy 备用加速", Prefix: "https://gh-proxy.com/", WithAPI: true},
}

var debianMirrors = []string{
	"https://mirrors.aliyun.com/debian/",
	"https://mirrors.tuna.tsinghua.edu.cn/debian/",
	"https://deb.debian.org/debian/",
}

// NetConfig persists user-selected update/font mirror preferences in settings/kremote/update.json.
type NetConfig struct {
	Source       string `json:"source"`        // "auto" (default), "direct", "custom", or a BuiltinMirrors ID
	CustomMirror string `json:"custom_mirror"` // HTTPS prefix when Source == "custom", e.g. "https://my-gh.example.com/"
	ProxyURL     string `json:"proxy_url"`     // Optional http://, https://, socks5:// or socks5h:// proxy
}

func LoadNetConfig(dataDir string) (NetConfig, error) {
	cfg := NetConfig{Source: "auto"}
	if dataDir == "" {
		return cfg, nil
	}
	b, err := os.ReadFile(filepath.Join(dataDir, configFile))
	if err != nil {
		if os.IsNotExist(err) {
			return cfg, nil
		}
		return cfg, errors.New("无法读取更新源配置")
	}
	if len(strings.TrimSpace(string(b))) == 0 {
		return cfg, nil
	}
	if err := json.Unmarshal(b, &cfg); err != nil {
		return NetConfig{Source: "auto"}, errors.New("更新源配置格式无效")
	}
	cfg.Source = strings.TrimSpace(cfg.Source)
	if cfg.Source == "" {
		cfg.Source = "auto"
	}
	cfg.CustomMirror = strings.TrimSpace(cfg.CustomMirror)
	cfg.ProxyURL = strings.TrimSpace(cfg.ProxyURL)
	return cfg, nil
}

func normalizeMirrorPrefix(raw string) (string, error) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return "", errors.New("自定义加速站地址不能为空")
	}
	if !strings.Contains(s, "://") {
		s = "https://" + s
	}
	u, err := url.Parse(s)
	if err != nil || u.Host == "" {
		return "", errors.New("自定义加速站地址无效")
	}
	if u.Scheme != "https" {
		return "", errors.New("自定义加速站必须使用 HTTPS")
	}
	if u.User != nil || u.RawQuery != "" || u.Fragment != "" {
		return "", errors.New("自定义加速站不能包含账号密码或查询参数")
	}
	if !strings.HasSuffix(s, "/") {
		s += "/"
	}
	return s, nil
}

// resolveMirrors returns the ordered route list.
// Never route requests carrying a private github.token through third-party mirrors.
func resolveMirrors(cfg NetConfig, hasToken, isPluginUpdate bool) ([]Mirror, error) {
	if hasToken && isPluginUpdate {
		return []Mirror{DirectMirror}, nil
	}
	switch cfg.Source {
	case "", "auto":
		out := make([]Mirror, 0, len(BuiltinMirrors)+1)
		out = append(out, BuiltinMirrors...)
		out = append(out, DirectMirror)
		return out, nil
	case "direct":
		return []Mirror{DirectMirror}, nil
	case "custom":
		prefix, err := normalizeMirrorPrefix(cfg.CustomMirror)
		if err != nil {
			return nil, err
		}
		u, _ := url.Parse(prefix)
		return []Mirror{
			{ID: "custom", Name: "自定义加速 (" + u.Hostname() + ")", Prefix: prefix, WithAPI: true},
			DirectMirror,
		}, nil
	default:
		for _, m := range BuiltinMirrors {
			if m.ID == cfg.Source {
				return []Mirror{m, DirectMirror}, nil
			}
		}
		// Unknown legacy value falls back gracefully to auto chain.
		out := make([]Mirror, 0, len(BuiltinMirrors)+1)
		out = append(out, BuiltinMirrors...)
		out = append(out, DirectMirror)
		return out, nil
	}
}

var (
	caOnce     sync.Once
	mergedRoot *x509.CertPool
	caPaths    = []string{
		"/mnt/us/koreader/data/ca-bundle.crt",
		"/mnt/us/koreader/data/curl-ca-bundle.crt",
		"/etc/ssl/certs/ca-certificates.crt",
		"/etc/pki/tls/certs/ca-bundle.crt",
		"/etc/ssl/ca-bundle.pem",
		"/etc/ssl/cert.pem",
	}
)

func rootCAs() *x509.CertPool {
	caOnce.Do(func() {
		pool, err := x509.SystemCertPool()
		if err != nil || pool == nil {
			pool = x509.NewCertPool()
		}
		for _, p := range caPaths {
			if pemData, err := os.ReadFile(p); err == nil && len(pemData) > 0 {
				pool.AppendCertsFromPEM(pemData)
			}
		}
		mergedRoot = pool
	})
	return mergedRoot
}

func isOfficialGitHubHost(host string) bool {
	return host == "github.com" || host == "api.github.com" || strings.HasSuffix(host, ".githubusercontent.com")
}

func isKnownMirrorSibling(initialHost, targetHost string) bool {
	if initialHost == targetHost {
		return true
	}
	isGHProxy := func(h string) bool {
		return h == "gh-proxy.com" || h == "gh-proxy.org" ||
			strings.HasSuffix(h, ".gh-proxy.com") || strings.HasSuffix(h, ".gh-proxy.org")
	}
	if isGHProxy(initialHost) && isGHProxy(targetHost) {
		return true
	}
	return false
}

func isDebianMirrorHost(host string) bool {
	return host == "deb.debian.org" || strings.HasSuffix(host, ".debian.org") ||
		host == "mirrors.aliyun.com" || host == "mirrors.tuna.tsinghua.edu.cn"
}

func redirectPolicy(req *http.Request, via []*http.Request) error {
	req.Header.Del("Authorization")
	if len(via) > 5 || req.URL.Scheme != "https" {
		return errors.New("unexpected download redirect")
	}
	targetHost := strings.ToLower(req.URL.Hostname())
	if isOfficialGitHubHost(targetHost) {
		return nil
	}
	if len(via) > 0 {
		initialHost := strings.ToLower(via[0].URL.Hostname())
		if !isOfficialGitHubHost(initialHost) && !isDebianMirrorHost(initialHost) {
			if isKnownMirrorSibling(initialHost, targetHost) {
				return nil
			}
		}
		if isDebianMirrorHost(initialHost) && isDebianMirrorHost(targetHost) {
			return nil
		}
	}
	return errors.New("unexpected download redirect")
}

func newHTTPClient(cfg NetConfig, totalTimeout time.Duration) (*http.Client, error) {
	tr := &http.Transport{
		DialContext: (&net.Dialer{
			Timeout:   6 * time.Second,
			KeepAlive: 30 * time.Second,
		}).DialContext,
		TLSClientConfig: &tls.Config{
			RootCAs:    rootCAs(),
			MinVersion: tls.VersionTLS12,
		},
		ForceAttemptHTTP2:     false,
		MaxIdleConns:          6,
		MaxIdleConnsPerHost:   2,
		IdleConnTimeout:       30 * time.Second,
		TLSHandshakeTimeout:   6 * time.Second,
		ResponseHeaderTimeout: 12 * time.Second,
		ExpectContinueTimeout: 1 * time.Second,
	}
	if cfg.ProxyURL != "" {
		u, err := url.Parse(cfg.ProxyURL)
		if err != nil || u.Host == "" {
			return nil, errors.New("更新代理地址无效")
		}
		switch u.Scheme {
		case "http", "https", "socks5", "socks5h":
		default:
			return nil, errors.New("更新代理仅支持 http、https 或 socks5")
		}
		tr.Proxy = http.ProxyURL(u)
	}
	return &http.Client{
		Timeout:       totalTimeout,
		Transport:     tr,
		CheckRedirect: redirectPolicy,
	}, nil
}

// rewriteURL prepends a mirror prefix for GitHub URLs only.
func rewriteURL(m Mirror, rawURL string) (string, bool) {
	if m.Prefix == "" {
		return rawURL, true
	}
	u, err := url.Parse(rawURL)
	if err != nil {
		return rawURL, false
	}
	host := strings.ToLower(u.Hostname())
	if host == "api.github.com" {
		if !m.WithAPI {
			return "", false
		}
		return m.Prefix + rawURL, true
	}
	if host == "github.com" || host == "raw.githubusercontent.com" {
		return m.Prefix + rawURL, true
	}
	return "", false
}

// candidateAssetURLs expands a public asset URL across configured mirrors.
// Non-GitHub Debian font archives automatically try domestic Debian mirrors first unless direct-only.
func candidateAssetURLs(mirrors []Mirror, rawURL string) []struct {
	url    string
	source string
} {
	u, err := url.Parse(rawURL)
	if err == nil && strings.ToLower(u.Hostname()) == "deb.debian.org" && strings.HasPrefix(u.Path, "/debian/") {
		suffix := strings.TrimPrefix(u.Path, "/debian/")
		directOnly := len(mirrors) == 1 && mirrors[0].Prefix == ""
		if directOnly {
			return []struct{ url, source string }{{rawURL, DirectMirror.Name}}
		}
		out := make([]struct{ url, source string }, 0, len(debianMirrors))
		for _, base := range debianMirrors {
			label := "Debian 官方源"
			if strings.Contains(base, "aliyun.com") {
				label = "阿里云开源镜像"
			} else if strings.Contains(base, "tsinghua.edu.cn") {
				label = "清华 TUNA 镜像"
			}
			out = append(out, struct{ url, source string }{base + suffix, label})
		}
		return out
	}

	out := make([]struct{ url, source string }, 0, len(mirrors))
	seen := map[string]bool{}
	for _, m := range mirrors {
		mapped, ok := rewriteURL(m, rawURL)
		if !ok || seen[mapped] {
			continue
		}
		seen[mapped] = true
		out = append(out, struct{ url, source string }{mapped, m.Name})
	}
	if len(out) == 0 {
		out = append(out, struct{ url, source string }{rawURL, DirectMirror.Name})
	}
	return out
}

// latestManifest is the optional zero-API-quota manifest uploaded alongside Release assets as latest.json.
type latestManifest struct {
	Tag    string `json:"tag_name"`
	Body   string `json:"body"`
	Asset  string `json:"asset,omitempty"`
	Digest string `json:"digest"`
}

var (
	metaVerRe = regexp.MustCompile(`version\s*=\s*"((?:0|[1-9][0-9]{0,7})(?:\.(?:0|[1-9][0-9]{0,7})){2})"`)
	shaLineRe = regexp.MustCompile(`(?i)^([0-9a-f]{64})\s+\*?([^\s]+)$`)
)

func parseSHA256Text(raw, expectedName string) (string, error) {
	for _, line := range strings.Split(strings.TrimSpace(raw), "\n") {
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		m := shaLineRe.FindStringSubmatch(line)
		if m != nil && (expectedName == "" || filepath.Base(m[2]) == expectedName) {
			sum := strings.ToLower(m[1])
			if _, err := hex.DecodeString(sum); err == nil && len(sum) == 64 {
				return sum, nil
			}
		}
	}
	return "", errors.New("缺少可信的 SHA-256 校验值")
}

func extractChangelogNotes(changelog, versionTag string) string {
	ver := strings.TrimPrefix(versionTag, "v")
	header := "## v" + ver
	lines := strings.Split(strings.ReplaceAll(changelog, "\r\n", "\n"), "\n")
	inSection := false
	var buf []string
	for _, line := range lines {
		if !inSection {
			if strings.TrimSpace(line) == header {
				inSection = true
			}
			continue
		}
		if strings.HasPrefix(line, "## ") {
			break
		}
		buf = append(buf, line)
	}
	return strings.TrimSpace(strings.Join(buf, "\n"))
}

func fetchBytes(ctx context.Context, client *http.Client, targetURL, accept, token string, limit int64) ([]byte, int, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, targetURL, nil)
	if err != nil {
		return nil, 0, err
	}
	if accept != "" {
		req.Header.Set("Accept", accept)
	}
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := client.Do(req)
	if err != nil {
		return nil, 0, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, resp.StatusCode, fmt.Errorf("HTTP %d", resp.StatusCode)
	}
	b, err := io.ReadAll(io.LimitReader(resp.Body, limit+1))
	if err != nil || int64(len(b)) > limit {
		return nil, resp.StatusCode, errors.New("下载不完整或文件过大")
	}
	return b, resp.StatusCode, nil
}

// checkViaMirror queries a single route using:
// 1) GitHub REST API (/releases/latest) if supported by the route;
// 2) Release static manifest (releases/latest/download/latest.json, zero API quota);
// 3) Static tag + .zip.sha256 + CHANGELOG.md fallback (works on all raw/release mirrors).
func checkViaMirror(parent context.Context, client *http.Client, m Mirror) (Result, int64, error) {
	ctx, cancel := context.WithTimeout(parent, 8*time.Second)
	defer cancel()

	// Route 1: GitHub Releases API when available.
	if apiURL, ok := rewriteURL(m, api+"/latest"); ok {
		if raw, _, err := fetchBytes(ctx, client, apiURL, "application/vnd.github+json", "", 1<<20); err == nil {
			if res, assetID, parseErr := parseReleaseJSON(raw); parseErr == nil {
				res.Source = m.Name
				return res, assetID, nil
			}
		}
	}

	// Route 2: Zero-quota static latest.json asset in GitHub Releases.
	if manifestURL, ok := rewriteURL(m, githubWeb+"/releases/latest/download/latest.json"); ok {
		if raw, _, err := fetchBytes(ctx, client, manifestURL, "application/json", "", 64<<10); err == nil {
			var mf latestManifest
			if json.Unmarshal(raw, &mf) == nil && tag.MatchString(mf.Tag) {
				wantZip := "Kindle_KRemote_KOReader_" + mf.Tag + ".zip"
				if mf.Asset == "" || mf.Asset == wantZip {
					sum := strings.TrimPrefix(mf.Digest, "sha256:")
					if _, e := hex.DecodeString(sum); e == nil && len(sum) == 64 {
						notes, _, _ := strings.Cut(mf.Body, "[对应版本源码](")
						return Result{
							Version: mf.Tag,
							Notes:   strings.TrimSpace(notes),
							Digest:  strings.ToLower(sum),
							Source:  m.Name,
						}, 0, nil
					}
				}
			}
		}
	}

	// Route 3: Static _meta.lua + Release .zip.sha256 + CHANGELOG.md fallback.
	metaURL, ok := rewriteURL(m, githubRaw+"/main/koreader/kremote.koplugin/_meta.lua")
	if !ok {
		return Result{}, 0, errors.New("当前镜像不支持检查版本")
	}
	metaRaw, _, err := fetchBytes(ctx, client, metaURL, "", "", 16<<10)
	if err != nil {
		return Result{}, 0, err
	}
	sub := metaVerRe.FindSubmatch(metaRaw)
	if sub == nil {
		return Result{}, 0, errors.New("无法解析远端版本号")
	}
	verTag := "v" + string(sub[1])
	if !tag.MatchString(verTag) {
		return Result{}, 0, errors.New("正式版信息无效")
	}
	zipName := "Kindle_KRemote_KOReader_" + verTag + ".zip"
	shaURL, ok := rewriteURL(m, githubWeb+"/releases/download/"+verTag+"/"+zipName+".sha256")
	if !ok {
		return Result{}, 0, errors.New("无法构造校验文件地址")
	}
	shaRaw, _, err := fetchBytes(ctx, client, shaURL, "", "", 4096)
	if err != nil {
		return Result{}, 0, err
	}
	sum, err := parseSHA256Text(string(shaRaw), zipName)
	if err != nil {
		return Result{}, 0, err
	}
	var notes string
	if logURL, ok := rewriteURL(m, githubRaw+"/"+verTag+"/CHANGELOG.md"); ok {
		if logRaw, _, e := fetchBytes(ctx, client, logURL, "", "", 256<<10); e == nil {
			notes = extractChangelogNotes(string(logRaw), verTag)
		}
	}
	return Result{
		Version: verTag,
		Notes:   notes,
		Digest:  sum,
		Source:  m.Name,
	}, 0, nil
}

func mirrorDomainGroup(m Mirror) string {
	if m.Prefix == "" {
		return "github.com"
	}
	u, err := url.Parse(m.Prefix)
	if err != nil {
		return m.Prefix
	}
	h := strings.ToLower(u.Hostname())
	if strings.HasSuffix(h, ".gh-proxy.org") || strings.HasSuffix(h, ".gh-proxy.com") || h == "gh-proxy.org" || h == "gh-proxy.com" {
		return "gh-proxy"
	}
	return h
}

// verifyDigestCrossOrigin cross-checks a third-party mirror's reported SHA-256 against
// an independent origin (official GitHub or a distinct mirror operator) when reachable.
// If an independent origin responds with a different valid SHA-256, it aborts immediately.
func verifyDigestCrossOrigin(parent context.Context, client *http.Client, chosen Mirror, verTag, wantDigest string, pool []Mirror) error {
	if chosen.Prefix == "" || chosen.ID == "custom" {
		return nil
	}
	chosenGroup := mirrorDomainGroup(chosen)
	zipName := "Kindle_KRemote_KOReader_" + verTag + ".zip"
	rawSHAURL := githubWeb + "/releases/download/" + verTag + "/" + zipName + ".sha256"

	// Order independent verifiers: distinct domestic operator domains first so mainland
	// users do not stall 3.5s waiting for github.com to time out, then official GitHub.
	var verifiers []Mirror
	for _, cand := range pool {
		if cand.Prefix != "" && mirrorDomainGroup(cand) != chosenGroup {
			verifiers = append(verifiers, cand)
		}
	}
	for _, cand := range BuiltinMirrors {
		if mirrorDomainGroup(cand) != chosenGroup {
			dup := false
			for _, existing := range verifiers {
				if existing.ID == cand.ID {
					dup = true
					break
				}
			}
			if !dup {
				verifiers = append(verifiers, cand)
			}
		}
	}
	verifiers = append(verifiers, DirectMirror)

	tried := 0
	for _, v := range verifiers {
		if tried >= 2 {
			break
		}
		shaURL, ok := rewriteURL(v, rawSHAURL)
		if !ok {
			continue
		}
		tried++
		ctx, cancel := context.WithTimeout(parent, 3500*time.Millisecond)
		raw, _, err := fetchBytes(ctx, client, shaURL, "", "", 4096)
		cancel()
		if err != nil {
			continue
		}
		got, err := parseSHA256Text(string(raw), zipName)
		if err != nil {
			continue
		}
		if got != wantDigest {
			return errors.New("加速源校验值与独立源不一致，已中止更新。请切换为 GitHub 官方直连后重试")
		}
		return nil
	}
	return nil
}
