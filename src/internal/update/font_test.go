package update

import (
	"archive/tar"
	"archive/zip"
	"bytes"
	"compress/flate"
	"compress/gzip"
	"crypto/sha256"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func testAsset(name, body string) fontAsset {
	return fontAsset{name, "https://example.test/" + name, fmt.Sprintf("%x", sha256.Sum256([]byte(body))), int64(len(body))}
}

func TestFontDownload(t *testing.T) {
	const license, font = "test OFL", "font"
	pkg := fontPackage{license: testAsset("Test-OFL.txt", license), font: testAsset("Test.ttf", font)}
	for _, tc := range []struct {
		name, ofl, ttf string
		ok             bool
	}{
		{"complete", license, font, true},
		{"bad license", "fake OFL", font, false},
		{"wrong hash", license, "fake", false},
		{"truncated", license, "fon", false},
		{"oversized", license, "fonts", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			client := &http.Client{Transport: transport(func(r *http.Request) *http.Response {
				body := tc.ofl
				if r.URL.String() == pkg.font.url {
					body = tc.ttf
				} else if r.URL.String() != pkg.license.url {
					t.Fatal(r.URL)
				}
				return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(body))}
			})}
			if err := downloadFont(client, dir, pkg); (err == nil) != tc.ok {
				t.Fatalf("download: %v", err)
			}
			wantFiles := 0
			if tc.ok {
				wantFiles = 2
				if err := downloadFont(client, dir, pkg); err == nil {
					t.Fatal("overwriting existing font")
				}
				if err := os.Remove(filepath.Join(dir, pkg.font.name)); err != nil {
					t.Fatal(err)
				}
				if err := downloadFont(client, dir, pkg); err != nil {
					t.Fatal("reuse original OFL", err)
				}
				for _, a := range []fontAsset{pkg.font, pkg.license} {
					got, err := os.ReadFile(filepath.Join(dir, a.name))
					if err != nil || fmt.Sprintf("%x", sha256.Sum256(got)) != a.sha {
						t.Fatalf("%s content %q, err %v", a.name, got, err)
					}
				}
			}
			files, err := os.ReadDir(dir)
			if err != nil || len(files) != wantFiles {
				t.Fatalf("unexpected files: %v %v", files, err)
			}
		})
	}
}

func TestFontArchive(t *testing.T) {
	var buf bytes.Buffer
	writer := zip.NewWriter(&buf)
	for _, name := range []string{"A.ttf", "other.ttf"} {
		f, err := writer.Create(name)
		if err != nil {
			t.Fatal(err)
		}
		if _, err = f.Write([]byte("abcd")); err != nil {
			t.Fatal(err)
		}
	}
	if err := writer.Close(); err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	archive := testAsset("fonts.zip", buf.String())
	if err := os.WriteFile(filepath.Join(dir, archive.name), buf.Bytes(), 0600); err != nil {
		t.Fatal(err)
	}
	pkg := fontPackage{archive: &archive, font: testAsset("A.ttf", "abcd")}
	if err := extractFont(dir, pkg); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(dir, "other.ttf")); !os.IsNotExist(err) {
		t.Fatal("unexpected archive member written")
	}
}

func TestFontRangeDownload(t *testing.T) {
	const font = "test regular face"
	var compressed bytes.Buffer
	writer, err := flate.NewWriter(&compressed, flate.DefaultCompression)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := io.WriteString(writer, font); err != nil {
		t.Fatal(err)
	}
	if err := writer.Close(); err != nil {
		t.Fatal(err)
	}
	raw := compressed.String()
	span := fmt.Sprintf("100-%d", 100+len(raw)-1)
	contentRange := "bytes " + span + "/1000"
	for _, tc := range []struct {
		name                   string
		status                 int
		header, body, expected string
	}{
		{"regular", 206, contentRange, raw, font},
		{"full archive", 200, "", raw, font},
		{"wrong range", 206, "bytes 0-5/1000", raw, font},
		{"truncated", 206, contentRange, raw[:len(raw)-1], font},
		{"corrupt payload", 206, contentRange, string([]byte{raw[0] ^ 1}) + raw[1:], font},
		{"wrong font", 206, contentRange, raw, strings.ToUpper(font)},
	} {
		t.Run(tc.name, func(t *testing.T) {
			archive := testAsset("regular.deflate", raw)
			pkg := fontPackage{archive: &archive, deflateOffset: 100, license: testAsset("license.txt", "OFL"), font: testAsset("regular.ttf", tc.expected)}
			dir := t.TempDir()
			client := &http.Client{Transport: transport(func(r *http.Request) *http.Response {
				resp := &http.Response{StatusCode: 200, Header: make(http.Header)}
				switch r.URL.String() {
				case pkg.license.url:
					if r.Header.Get("Range") != "" {
						t.Fatal("range applied to license")
					}
					resp.Body = io.NopCloser(strings.NewReader("OFL"))
				case archive.url:
					if r.Header.Get("Range") != "bytes="+span || r.Header.Get("Accept-Encoding") != "identity" {
						t.Fatal(r.Header)
					}
					resp.StatusCode = tc.status
					resp.Header.Set("Content-Range", tc.header)
					resp.Body = io.NopCloser(strings.NewReader(tc.body))
				default:
					t.Fatal(r.URL)
				}
				return resp
			})}
			err := downloadFont(client, dir, pkg)
			if tc.name != "regular" {
				files, readErr := os.ReadDir(dir)
				if err == nil || readErr != nil || len(files) != 0 {
					t.Fatalf("download %v, files %v, read %v", err, files, readErr)
				}
				return
			}
			if err != nil {
				t.Fatal(err)
			}
			b, err := os.ReadFile(filepath.Join(dir, pkg.font.name))
			if err != nil || string(b) != font {
				t.Fatalf("font %q: %v", b, err)
			}
		})
	}
}

func TestMicroHeiArchive(t *testing.T) {
	for _, invalid := range []string{"", "missing", "corrupt", "symlink"} {
		t.Run("notice_"+invalid, func(t *testing.T) {
			var data bytes.Buffer
			gz := gzip.NewWriter(&data)
			tw := tar.NewWriter(gz)
			for _, name := range []string{"unrelated", "wqy-microhei.ttc", "LICENSE_Apache2.txt", "README.txt"} {
				body := name
				h := &tar.Header{Name: "wqy-microhei/" + name, Typeflag: tar.TypeReg}
				if name == "README.txt" {
					switch invalid {
					case "missing":
						continue
					case "corrupt":
						body = "readme.txt"
					case "symlink":
						h.Typeflag, h.Linkname, body = tar.TypeSymlink, "unrelated", ""
					}
				}
				h.Size = int64(len(body))
				if err := tw.WriteHeader(h); err != nil {
					t.Fatal(err)
				}
				if _, err := io.WriteString(tw, body); err != nil {
					t.Fatal(err)
				}
			}
			if err := tw.Close(); err != nil {
				t.Fatal(err)
			}
			if err := gz.Close(); err != nil {
				t.Fatal(err)
			}
			archive := testAsset("micro.tar.gz", data.String())
			notice := testAsset("notice.txt", "README.txt")
			pkg := fontPackage{archive: &archive, notice: &notice,
				font: testAsset("micro.ttc", "wqy-microhei.ttc"), license: testAsset("license.txt", "LICENSE_Apache2.txt")}
			pkg.font.url, pkg.license.url, pkg.notice.url = "", "", ""
			client := &http.Client{Transport: transport(func(r *http.Request) *http.Response {
				if r.URL.String() != archive.url {
					t.Fatal(r.URL)
				}
				return &http.Response{StatusCode: 200, Body: io.NopCloser(bytes.NewReader(data.Bytes()))}
			})}
			dir := t.TempDir()
			err := downloadFont(client, dir, pkg)
			if (err != nil) != (invalid != "") {
				t.Fatalf("download: %v", err)
			}
			files, err := os.ReadDir(dir)
			if err != nil {
				t.Fatal(err)
			}
			if invalid != "" {
				if len(files) != 0 {
					t.Fatal("published incomplete font")
				}
				return
			}
			if len(files) != 3 {
				t.Fatalf("unexpected files: %v", files)
			}
			for _, asset := range []fontAsset{pkg.font, pkg.license, notice} {
				b, err := os.ReadFile(filepath.Join(dir, asset.name))
				if err != nil || fmt.Sprintf("%x", sha256.Sum256(b)) != asset.sha {
					t.Fatal(asset.name, err)
				}
			}
		})
	}
}

func TestFontDestinationAndCredentials(t *testing.T) {
	ko := t.TempDir()
	data := filepath.Join(ko, "settings", "kremote")
	root := filepath.Join(ko, "plugins", plugin)
	for _, dir := range []string{data, root, filepath.Join(ko, "fonts")} {
		if err := os.MkdirAll(dir, 0700); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.WriteFile(filepath.Join(data, "github.token"), []byte("test-secret"), 0600); err != nil {
		t.Fatal(err)
	}
	called := 0
	client := &http.Client{Transport: transport(func(r *http.Request) *http.Response {
		called++
		if r.Header.Get("Authorization") != "" || r.URL.String() != fonts["wenkai"].license.url {
			t.Fatal("unexpected authenticated request or destination")
		}
		return &http.Response{StatusCode: 503, Body: io.NopCloser(strings.NewReader(""))}
	})}
	for _, id := range []string{"", "../filename", "https://example.test/font"} {
		if _, err := run(client, "font", "", root, data, id, ""); err == nil || called != 0 {
			t.Fatal("accepted arbitrary font")
		}
	}
	_, err := run(client, "font", "", root, data, "wenkai", "")
	if called != 1 || err == nil || !strings.Contains(err.Error(), "503") {
		t.Fatalf("unexpected result: %v", err)
	}
	if _, err = os.Stat(filepath.Join(data, "fonts")); !os.IsNotExist(err) {
		t.Fatal("plugin-specific fonts folder created")
	}
	for id, pkg := range fonts {
		file := filepath.Join(ko, "fonts", pkg.font.name)
		if err := os.WriteFile(file, []byte("user font"), 0600); err != nil {
			t.Fatal(err)
		}
		if _, err := run(client, "font", "", root, data, id, ""); err == nil || called != 1 {
			t.Fatal("should detect local file before downloading")
		}
		if b, err := os.ReadFile(file); err != nil || string(b) != "user font" {
			t.Fatal("user file modified")
		}
	}
}

func TestFontMirrorFailoverAndDebianMirrors(t *testing.T) {
	const oflBody = "SIL OFL test"
	const ttfBody = "verified font payload"
	pkg := fontPackage{
		license: fontAsset{"Test-OFL.txt", "https://raw.githubusercontent.com/org/font/v1/OFL.txt", fmt.Sprintf("%x", sha256.Sum256([]byte(oflBody))), int64(len(oflBody))},
		font:    fontAsset{"Test.ttf", "https://github.com/org/font/releases/download/v1/Test.ttf", fmt.Sprintf("%x", sha256.Sum256([]byte(ttfBody))), int64(len(ttfBody))},
	}
	mirrors := []Mirror{
		{ID: "m1", Name: "镜像一", Prefix: "https://m1.example.test/"},
		{ID: "m2", Name: "镜像二", Prefix: "https://m2.example.test/"},
		DirectMirror,
	}
	dir := t.TempDir()
	client := &http.Client{Transport: transport(func(r *http.Request) *http.Response {
		u := r.URL.String()
		switch {
		case strings.HasPrefix(u, "https://m1.example.test/"):
			// First mirror returns wrong bytes (tests O_EXCL cleanup before trying m2).
			return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader("corrupt"))}
		case u == "https://m2.example.test/"+pkg.license.url:
			return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(oflBody))}
		case u == "https://m2.example.test/"+pkg.font.url:
			return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(ttfBody))}
		default:
			t.Fatalf("unexpected font request: %s", u)
			return nil
		}
	})}
	src, err := downloadFontWithMirrors(client, mirrors, dir, pkg)
	if err != nil || src != "镜像二" {
		t.Fatalf("expected failover to 镜像二, got src=%q err=%v", src, err)
	}

	// Verify Debian font archive expands to domestic Debian mirrors before deb.debian.org.
	debCandidates := candidateAssetURLs(mirrors, fonts["wqy-microhei"].archive.url)
	if len(debCandidates) < 3 || !strings.Contains(debCandidates[0].url, "mirrors.aliyun.com/debian/") || debCandidates[len(debCandidates)-1].url != fonts["wqy-microhei"].archive.url {
		t.Fatalf("unexpected Debian candidates: %+v", debCandidates)
	}
	directDeb := candidateAssetURLs([]Mirror{DirectMirror}, fonts["wqy-microhei"].archive.url)
	if len(directDeb) != 1 || directDeb[0].url != fonts["wqy-microhei"].archive.url {
		t.Fatalf("direct mode should not rewrite Debian URL: %+v", directDeb)
	}
}
