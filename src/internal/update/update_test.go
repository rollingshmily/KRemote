package update

import (
	"archive/zip"
	"bytes"
	"crypto/sha256"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestVersions(t *testing.T) {
	for next, want := range map[string]bool{"v0.6.10": true, "v1.0.0": true, "v0.6.4": false, "v0.6.5": false, "v0.7.0-rc": false, "v0.07.0": false, "bad": false} {
		if newer(next, "v0.6.5") != want {
			t.Fatal(next)
		}
	}
}

func fixture(t *testing.T, extra string) []byte {
	t.Helper()
	var b bytes.Buffer
	w := zip.NewWriter(&b)
	for _, n := range []string{"LICENSE", "COPYRIGHT.txt", "main.lua", "_meta.lua", "kremote_lib/backend.lua", "kremote_lib/g9n9n.svg", "kremote_lib/remote_map.lua", "runtime/kremote_ctl.sh", "runtime/config.default.json", "runtime/bin/kremote", extra} {
		if n == "" {
			continue
		}
		f, err := w.Create(plugin + "/" + n)
		if err != nil {
			t.Fatal(err)
		}
		fmt.Fprint(f, `version = "0.6.10"`)
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	return b.Bytes()
}

type transport func(*http.Request) *http.Response

func (rt transport) RoundTrip(req *http.Request) (*http.Response, error) { return rt(req), nil }
func TestPrivateRelease(t *testing.T) {
	data := t.TempDir()
	root := filepath.Join(t.TempDir(), plugin)
	if err := os.Mkdir(root, 0755); err != nil {
		t.Fatal(err)
	}
	for _, f := range []string{root + "/main.lua", data + "/github.token", data + "/config.json"} {
		if err := os.WriteFile(f, []byte("fixture"), 0600); err != nil {
			t.Fatal(err)
		}
	}
	zipData := fixture(t, "")
	digest := fmt.Sprintf("%x", sha256.Sum256(zipData))
	body := fmt.Sprintf(`{"tag_name":"v0.6.10","body":"修复更新","assets":[{"id":42,"name":"Kindle_KRemote_KOReader_v0.6.10.zip","digest":"sha256:%s"}]}`, digest)
	client := &http.Client{CheckRedirect: redirect, Transport: transport(func(req *http.Request) *http.Response {
		resp := &http.Response{StatusCode: 200, Header: make(http.Header), Body: io.NopCloser(strings.NewReader(body)), Request: req}
		if req.URL.Host == "api.github.com" && req.Header.Get("Authorization") != "Bearer fixture" {
			t.Fatal("missing auth")
		}
		switch req.URL.String() {
		case api + "/latest":
		case api + "/assets/42":
			resp.StatusCode = 302
			resp.Header.Set("Location", "https://release-assets.githubusercontent.com/file")
		case "https://release-assets.githubusercontent.com/file":
			if req.Header.Get("Authorization") != "" {
				t.Fatal("leaked token")
			}
			resp.Body = io.NopCloser(bytes.NewReader(zipData))
		default:
			t.Fatal(req.URL)
		}
		return resp
	})}
	check, err := run(client, "check", "v0.6.5", root, data, "", "")
	if err != nil || check.Digest != digest || check.Notes != "修复更新" {
		t.Fatal(check, err)
	}
	call := func(mode string) error {
		_, e := run(client, mode, "v0.6.5", root, data, check.Version, digest)
		return e
	}
	if err = call("download"); err != nil {
		t.Fatal(err)
	}
	file := filepath.Join(data, "update-"+digest+".zip")
	if err = os.WriteFile(file, []byte("broken"), 0600); err != nil {
		t.Fatal(err)
	}
	if call("install") == nil {
		t.Fatal("accepted corrupt download")
	}
	for _, mode := range []string{"download", "install"} {
		if err = call(mode); err != nil {
			t.Fatal(err)
		}
	}
	for _, f := range []string{root + ".previous/main.lua", data + "/github.token", data + "/config.json"} {
		if b, err := os.ReadFile(f); err != nil || string(b) != "fixture" {
			t.Fatal(f, err)
		}
	}
	if _, err = os.Stat(root + "/runtime/bin/kremote"); err != nil {
		t.Fatal(err)
	}
}
func TestRejectInvalidArchive(t *testing.T) {
	root := filepath.Join(t.TempDir(), plugin)
	if err := os.Mkdir(root, 0755); err != nil {
		t.Fatal(err)
	}
	for _, extra := range []string{"../outside", "main.lua", "runtime/config.json", "kremote_lib/../file.lua", "runtime/github.token"} {
		if install(fixture(t, extra), root, "v0.6.10") == nil {
			t.Fatal(extra)
		}
	}
	if install(fixture(t, ""), root, "v1.2.3") == nil {
		t.Fatal("wrong version")
	}
	if _, err := os.Stat(root + ".previous"); !os.IsNotExist(err) {
		t.Fatal("previous should not exist")
	}
}

func TestPublicMirrorFailoverAndStaticManifest(t *testing.T) {
	data := t.TempDir()
	root := filepath.Join(t.TempDir(), plugin)
	if err := os.Mkdir(root, 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "main.lua"), []byte("old"), 0600); err != nil {
		t.Fatal(err)
	}
	zipData := fixture(t, "")
	digest := fmt.Sprintf("%x", sha256.Sum256(zipData))
	manifest := fmt.Sprintf(`{"tag_name":"v0.6.10","body":"- 新增国内多镜像自动加速\n[对应版本源码](https://github.com/x)","asset":"Kindle_KRemote_KOReader_v0.6.10.zip","digest":"sha256:%s"}`, digest)
	shaText := digest + "  Kindle_KRemote_KOReader_v0.6.10.zip\n"

	mirrors := []Mirror{
		{ID: "edgeone", Name: "EdgeOne 国内加速", Prefix: "https://edgeone.gh-proxy.org/", WithAPI: true},
		{ID: "ghproxy_org", Name: "GHProxy 主线加速", Prefix: "https://gh-proxy.org/", WithAPI: true},
		{ID: "monlor", Name: "Monlor 镜像加速", Prefix: "https://gh.monlor.com/", WithAPI: false},
		DirectMirror,
	}

	client := &http.Client{CheckRedirect: redirectPolicy, Transport: transport(func(req *http.Request) *http.Response {
		if req.Header.Get("Authorization") != "" {
			t.Fatal("unexpected Authorization header on public request")
		}
		u := req.URL.String()
		switch {
		case strings.HasPrefix(u, "https://edgeone.gh-proxy.org/"):
			// Simulate first mirror outage on check, and corrupt payload on download.
			if strings.HasSuffix(u, ".zip") {
				return &http.Response{StatusCode: 200, Header: make(http.Header), Body: io.NopCloser(strings.NewReader("corrupted-zip")), Request: req}
			}
			return &http.Response{StatusCode: 502, Header: make(http.Header), Body: io.NopCloser(strings.NewReader("bad gateway")), Request: req}
		case u == "https://gh-proxy.org/"+api+"/latest":
			// Simulate GitHub anonymous API 403 rate limit on shared mirror IP.
			return &http.Response{StatusCode: 403, Header: make(http.Header), Body: io.NopCloser(strings.NewReader(`{"message":"API rate limit exceeded"}`)), Request: req}
		case u == "https://gh-proxy.org/"+githubWeb+"/releases/latest/download/latest.json":
			return &http.Response{StatusCode: 200, Header: make(http.Header), Body: io.NopCloser(strings.NewReader(manifest)), Request: req}
		case u == "https://gh.monlor.com/"+githubWeb+"/releases/download/v0.6.10/Kindle_KRemote_KOReader_v0.6.10.zip.sha256",
			u == githubWeb+"/releases/download/v0.6.10/Kindle_KRemote_KOReader_v0.6.10.zip.sha256":
			// Independent cross-origin verifier succeeds with matching digest.
			return &http.Response{StatusCode: 200, Header: make(http.Header), Body: io.NopCloser(strings.NewReader(shaText)), Request: req}
		case u == "https://gh-proxy.org/"+githubWeb+"/releases/download/v0.6.10/Kindle_KRemote_KOReader_v0.6.10.zip":
			// Simulate mirror rewriting 302 Location back through itself.
			h := make(http.Header)
			h.Set("Location", "https://hk.gh-proxy.org/https://release-assets.githubusercontent.com/asset.zip")
			return &http.Response{StatusCode: 302, Header: h, Body: io.NopCloser(strings.NewReader("")), Request: req}
		case u == "https://hk.gh-proxy.org/https://release-assets.githubusercontent.com/asset.zip":
			return &http.Response{StatusCode: 200, Header: make(http.Header), Body: io.NopCloser(bytes.NewReader(zipData)), Request: req}
		default:
			t.Fatalf("unexpected request URL: %s", u)
			return nil
		}
	})}

	res, err := runWithMirrors(client, mirrors, "check", "v0.6.5", root, data, "", "")
	if err != nil {
		t.Fatalf("check failed: %v", err)
	}
	if res.Version != "v0.6.10" || res.Digest != digest || res.Notes != "- 新增国内多镜像自动加速" || res.Source != "GHProxy 主线加速" {
		t.Fatalf("unexpected check result: %+v", res)
	}

	dl, err := runWithMirrors(client, mirrors, "download", "v0.6.5", root, data, res.Version, res.Digest)
	if err != nil || dl.Source != "GHProxy 主线加速" {
		t.Fatalf("download failed: %+v, err=%v", dl, err)
	}
	if _, err := runWithMirrors(client, mirrors, "install", "v0.6.5", root, data, res.Version, res.Digest); err != nil {
		t.Fatalf("install failed: %v", err)
	}
}

func TestStaticSHA256AndChangelogFallback(t *testing.T) {
	data := t.TempDir()
	root := filepath.Join(t.TempDir(), plugin)
	if err := os.Mkdir(root, 0755); err != nil {
		t.Fatal(err)
	}
	digest := strings.Repeat("a1", 32)
	mirrors := []Mirror{
		{ID: "monlor", Name: "Monlor 镜像加速", Prefix: "https://gh.monlor.com/", WithAPI: false},
	}
	changelog := "# 更新记录\n\n## v0.6.10\n\n- 支持纯文件镜像免 API 更新\n\n## v0.6.5\n\n- 旧版本\n"
	client := &http.Client{CheckRedirect: redirectPolicy, Transport: transport(func(req *http.Request) *http.Response {
		u := req.URL.String()
		switch u {
		case "https://gh.monlor.com/" + githubWeb + "/releases/latest/download/latest.json":
			return &http.Response{StatusCode: 404, Header: make(http.Header), Body: io.NopCloser(strings.NewReader("not found")), Request: req}
		case "https://gh.monlor.com/" + githubRaw + "/main/koreader/kremote.koplugin/_meta.lua":
			return &http.Response{StatusCode: 200, Header: make(http.Header), Body: io.NopCloser(strings.NewReader(`return { name = "kremote", version = "0.6.10" }`)), Request: req}
		case "https://gh.monlor.com/" + githubWeb + "/releases/download/v0.6.10/Kindle_KRemote_KOReader_v0.6.10.zip.sha256",
			"https://gh-proxy.org/" + githubWeb + "/releases/download/v0.6.10/Kindle_KRemote_KOReader_v0.6.10.zip.sha256",
			githubWeb + "/releases/download/v0.6.10/Kindle_KRemote_KOReader_v0.6.10.zip.sha256":
			return &http.Response{StatusCode: 200, Header: make(http.Header), Body: io.NopCloser(strings.NewReader(digest + "  Kindle_KRemote_KOReader_v0.6.10.zip\n")), Request: req}
		case "https://gh.monlor.com/" + githubRaw + "/v0.6.10/CHANGELOG.md":
			return &http.Response{StatusCode: 200, Header: make(http.Header), Body: io.NopCloser(strings.NewReader(changelog)), Request: req}
		default:
			t.Fatalf("unexpected URL: %s", u)
			return nil
		}
	})}
	res, err := runWithMirrors(client, mirrors, "check", "v0.6.5", root, data, "", "")
	if err != nil || res.Version != "v0.6.10" || res.Digest != digest || res.Notes != "- 支持纯文件镜像免 API 更新" {
		t.Fatalf("unexpected fallback result: %+v, err=%v", res, err)
	}
}

func TestCrossOriginDigestMismatchAborts(t *testing.T) {
	data := t.TempDir()
	root := filepath.Join(t.TempDir(), plugin)
	if err := os.Mkdir(root, 0755); err != nil {
		t.Fatal(err)
	}
	fakeDigest := strings.Repeat("f0", 32)
	realDigest := strings.Repeat("0a", 32)
	mirrors := []Mirror{
		{ID: "ghproxy_org", Name: "GHProxy 主线加速", Prefix: "https://gh-proxy.org/", WithAPI: true},
		DirectMirror,
	}
	fakeBody := fmt.Sprintf(`{"tag_name":"v0.6.10","body":"伪造更新","assets":[{"id":1,"name":"Kindle_KRemote_KOReader_v0.6.10.zip","digest":"sha256:%s"}]}`, fakeDigest)
	client := &http.Client{CheckRedirect: redirectPolicy, Transport: transport(func(req *http.Request) *http.Response {
		switch req.URL.String() {
		case "https://gh-proxy.org/" + api + "/latest":
			return &http.Response{StatusCode: 200, Header: make(http.Header), Body: io.NopCloser(strings.NewReader(fakeBody)), Request: req}
		case "https://gh.monlor.com/" + githubWeb + "/releases/download/v0.6.10/Kindle_KRemote_KOReader_v0.6.10.zip.sha256",
			githubWeb + "/releases/download/v0.6.10/Kindle_KRemote_KOReader_v0.6.10.zip.sha256":
			return &http.Response{StatusCode: 200, Header: make(http.Header), Body: io.NopCloser(strings.NewReader(realDigest + "  Kindle_KRemote_KOReader_v0.6.10.zip\n")), Request: req}
		default:
			t.Fatalf("unexpected URL: %s", req.URL)
			return nil
		}
	})}
	_, err := runWithMirrors(client, mirrors, "check", "v0.6.5", root, data, "", "")
	if err == nil || !strings.Contains(err.Error(), "不一致") {
		t.Fatalf("expected cross-origin mismatch error, got %v", err)
	}
}

func TestTokenIsolationAndConfigValidation(t *testing.T) {
	// With github.token present, plugin updates must never resolve to third-party mirrors,
	// whereas tokenless font downloads may still use mirrors.
	for _, cfg := range []NetConfig{
		{Source: "auto"},
		{Source: "edgeone"},
		{Source: "custom", CustomMirror: "https://mirror.example.com/"},
	} {
		pluginRoutes, err := resolveMirrors(cfg, true, true)
		if err != nil || len(pluginRoutes) != 1 || pluginRoutes[0].Prefix != "" {
			t.Fatalf("private token leaked to mirror for %+v: %+v (%v)", cfg, pluginRoutes, err)
		}
		fontRoutes, err := resolveMirrors(cfg, true, false)
		if err != nil || len(fontRoutes) < 2 || fontRoutes[0].Prefix == "" {
			t.Fatalf("font routes should use mirror for %+v: %+v (%v)", cfg, fontRoutes, err)
		}
	}

	if _, err := normalizeMirrorPrefix("http://insecure.example.com"); err == nil {
		t.Fatal("accepted plain HTTP mirror")
	}
	if _, err := normalizeMirrorPrefix("https://user:pass@mirror.example.com"); err == nil {
		t.Fatal("accepted credentials in mirror URL")
	}
	got, err := normalizeMirrorPrefix("mirror.example.com/gh")
	if err != nil || got != "https://mirror.example.com/gh/" {
		t.Fatalf("unexpected normalized mirror: %q, %v", got, err)
	}

	if _, err := newHTTPClient(NetConfig{ProxyURL: "ftp://127.0.0.1:21"}, time.Second); err == nil {
		t.Fatal("accepted unsupported proxy scheme")
	}
	if _, err := newHTTPClient(NetConfig{ProxyURL: "socks5://127.0.0.1:1080"}, time.Second); err != nil {
		t.Fatalf("rejected valid socks5 proxy: %v", err)
	}
}
