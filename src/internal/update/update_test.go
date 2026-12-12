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
