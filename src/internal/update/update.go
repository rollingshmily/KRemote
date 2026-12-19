// Package update checks the official GitHub release with automatic domestic mirror
// fallback. The reader starts a temporary copy of the binary, so updating the plugin
// does not overwrite the running file.
package update

import (
	"archive/zip"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"
)

const api = "https://api.github.com/repos/rollingshmily/Kremote/releases"
const plugin = "kremote.koplugin"
const maxZip = 16 << 20

type Result struct {
	Font    string `json:"font,omitempty"`
	Version string `json:"version,omitempty"`
	Notes   string `json:"notes,omitempty"`
	Digest  string `json:"digest,omitempty"`
	Source  string `json:"source,omitempty"`
	Error   string `json:"error,omitempty"`
}

type release struct {
	Tag        string `json:"tag_name"`
	Body       string `json:"body"`
	Draft      bool   `json:"draft"`
	Prerelease bool   `json:"prerelease"`
	Assets     []struct {
		ID     int64  `json:"id"`
		Name   string `json:"name"`
		Digest string `json:"digest"`
	} `json:"assets"`
}

var tag = regexp.MustCompile(`^v(0|[1-9][0-9]{0,7})\.(0|[1-9][0-9]{0,7})\.(0|[1-9][0-9]{0,7})$`)

func newer(next, current string) bool {
	a, b := tag.FindStringSubmatch(next), tag.FindStringSubmatch(current)
	if a == nil || b == nil {
		return false
	}
	for i := 1; i <= 3; i++ {
		x, _ := strconv.Atoi(a[i])
		y, _ := strconv.Atoi(b[i])
		if x != y {
			return x > y
		}
	}
	return false
}

func parseReleaseJSON(raw []byte) (Result, int64, error) {
	var r release
	if json.Unmarshal(raw, &r) != nil || r.Draft || r.Prerelease || !tag.MatchString(r.Tag) {
		return Result{}, 0, errors.New("正式版信息无效")
	}
	name := "Kindle_KRemote_KOReader_" + r.Tag + ".zip"
	for _, asset := range r.Assets {
		if asset.Name != name || asset.ID <= 0 {
			continue
		}
		sum := strings.TrimPrefix(asset.Digest, "sha256:")
		if _, err := hex.DecodeString(sum); err != nil || len(sum) != 64 || asset.Digest != "sha256:"+sum {
			return Result{}, 0, errors.New("缺少可信的 SHA-256 校验值")
		}
		notes, _, _ := strings.Cut(r.Body, "[对应版本源码](")
		return Result{
			Version: r.Tag,
			Notes:   strings.TrimSpace(notes),
			Digest:  strings.ToLower(sum),
		}, asset.ID, nil
	}
	return Result{Version: r.Tag}, 0, errors.New("正式版没有 Kindle 安装包")
}

func get(client *http.Client, path, token string, limit int64) ([]byte, error) {
	req, err := http.NewRequest("GET", api+path, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Accept", "application/vnd.github+json")
	if path != "/latest" {
		req.Header.Set("Accept", "application/octet-stream")
	}
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := client.Do(req)
	if err != nil {
		return nil, errors.New("无法连接 GitHub，请检查网络、系统时间和证书")
	}
	defer resp.Body.Close()
	switch resp.StatusCode {
	case 404:
		return nil, errors.New("未找到正式版或仓库为私有。请检查 settings/kremote/github.token 的读取权限。")
	case 401, 403:
		return nil, errors.New("GitHub 拒绝访问，请检查只读令牌或稍后重试")
	case 200:
	default:
		return nil, fmt.Errorf("GitHub 返回 HTTP %d", resp.StatusCode)
	}
	b, err := io.ReadAll(io.LimitReader(resp.Body, limit+1))
	if err != nil || int64(len(b)) > limit {
		return nil, errors.New("下载不完整或文件过大")
	}
	return b, nil
}

func redirect(req *http.Request, via []*http.Request) error {
	return redirectPolicy(req, via)
}

// Run separates cancellable network operations from the final local swap.
func Run(mode, current, root, data, target, digest string) (Result, error) {
	netCfg, cfgErr := LoadNetConfig(data)
	if cfgErr != nil && mode != "install" {
		return Result{}, cfgErr
	}
	timeout := 45 * time.Second
	switch mode {
	case "download":
		timeout = 2*time.Minute + 30*time.Second
	case "font":
		timeout = 4 * time.Minute
	}
	client, err := newHTTPClient(netCfg, timeout)
	if err != nil && mode != "install" {
		return Result{}, err
	}
	hasToken := false
	if data != "" {
		if t, e := os.ReadFile(filepath.Join(data, "github.token")); e == nil && strings.TrimSpace(string(t)) != "" {
			hasToken = true
		}
	}
	mirrors, err := resolveMirrors(netCfg, hasToken, mode != "font")
	if err != nil && mode != "install" {
		return Result{}, err
	}
	return runWithMirrors(client, mirrors, mode, current, root, data, target, digest)
}

func run(client *http.Client, mode, current, root, data, target, digest string) (Result, error) {
	return runWithMirrors(client, []Mirror{DirectMirror}, mode, current, root, data, target, digest)
}

func runWithMirrors(client *http.Client, mirrors []Mirror, mode, current, root, data, target, digest string) (Result, error) {
	var result Result
	if !filepath.IsAbs(root) || filepath.Base(root) != plugin || !filepath.IsAbs(data) {
		return result, errors.New("插件路径无效")
	}
	if len(mirrors) == 0 {
		mirrors = []Mirror{DirectMirror}
	}
	if mode == "font" {
		return installFontWithMirrors(client, mirrors, root, target)
	}
	if mode != "check" && (!newer(target, current) || len(digest) != 64) {
		return result, errors.New("更新版本或校验值无效")
	}
	if mode == "install" {
		if _, err := hex.DecodeString(digest); err != nil {
			return result, errors.New("校验值无效")
		}
		file := filepath.Join(data, "update-"+digest+".zip")
		f, err := os.Open(file)
		if err != nil {
			return result, err
		}
		b, err := io.ReadAll(io.LimitReader(f, maxZip+1))
		f.Close()
		if err != nil || len(b) > maxZip || fmt.Sprintf("%x", sha256.Sum256(b)) != digest {
			return result, errors.New("安装包校验失败")
		}
		if err = install(b, root, target); err != nil {
			return result, err
		}
		os.Remove(file)
		return Result{Version: target}, nil
	}
	if mode != "check" && mode != "download" {
		return result, errors.New("更新方式无效")
	}
	t, err := os.ReadFile(filepath.Join(data, "github.token"))
	if err != nil && !os.IsNotExist(err) {
		return result, errors.New("无法读取 GitHub 令牌")
	}
	token := strings.TrimSpace(string(t))

	// Private-token path or single direct route uses the official authenticated API flow.
	if token != "" || (len(mirrors) == 1 && mirrors[0].Prefix == "") {
		return runDirectAPI(client, mode, current, data, target, digest, token)
	}

	if mode == "check" {
		return checkPublicWithMirrors(client, mirrors, current)
	}
	return downloadPublicWithMirrors(client, mirrors, data, target, digest)
}

func runDirectAPI(client *http.Client, mode, current, data, target, digest, token string) (Result, error) {
	var result Result
	raw, err := get(client, "/latest", token, 1<<20)
	if err != nil {
		return result, err
	}
	var r release
	if json.Unmarshal(raw, &r) != nil || r.Draft || r.Prerelease || !tag.MatchString(r.Tag) {
		return result, errors.New("正式版信息无效")
	}
	if mode == "check" && !newer(r.Tag, current) {
		return Result{Version: current, Source: DirectMirror.Name}, nil
	}
	parsed, assetID, parseErr := parseReleaseJSON(raw)
	if parseErr != nil {
		return result, parseErr
	}
	parsed.Source = DirectMirror.Name
	if mode == "check" {
		return parsed, nil
	}
	if parsed.Version != target || digest != parsed.Digest {
		return result, errors.New("版本已变化，请重新检查更新")
	}
	b, err := get(client, fmt.Sprintf("/assets/%d", assetID), token, maxZip)
	if err != nil {
		return result, err
	}
	return saveVerifiedZip(data, parsed, b)
}

func checkPublicWithMirrors(client *http.Client, mirrors []Mirror, current string) (Result, error) {
	ctx := context.Background()
	var lastDirectErr error
	for _, m := range mirrors {
		if m.Prefix == "" {
			res, err := runDirectAPI(client, "check", current, "", "", "", "")
			if err == nil {
				return res, nil
			}
			lastDirectErr = err
			continue
		}
		res, _, err := checkViaMirror(ctx, client, m)
		if err != nil {
			// If version tag was valid and already <= current, treat as up to date.
			if res.Version != "" && tag.MatchString(res.Version) && !newer(res.Version, current) {
				return Result{Version: current, Source: m.Name}, nil
			}
			continue
		}
		if !newer(res.Version, current) {
			return Result{Version: current, Source: m.Name}, nil
		}
		if err := verifyDigestCrossOrigin(ctx, client, m, res.Version, res.Digest, mirrors); err != nil {
			return Result{}, err
		}
		return res, nil
	}
	if lastDirectErr != nil {
		return Result{}, lastDirectErr
	}
	return Result{}, errors.New("无法连接 GitHub 及加速镜像，请检查网络、下载源设置或系统时间")
}

func downloadPublicWithMirrors(client *http.Client, mirrors []Mirror, data, target, digest string) (Result, error) {
	zipName := "Kindle_KRemote_KOReader_" + target + ".zip"
	rawZipURL := githubWeb + "/releases/download/" + target + "/" + zipName
	ctx := context.Background()

	var lastErr error
	for _, m := range mirrors {
		dlURL, ok := rewriteURL(m, rawZipURL)
		if !ok {
			continue
		}
		dlCtx, cancel := context.WithTimeout(ctx, 25*time.Second)
		b, _, err := fetchBytes(dlCtx, client, dlURL, "application/octet-stream", "", maxZip)
		cancel()
		if err != nil && m.Prefix == "" {
			// Official direct fallback via REST API asset endpoint if browser URL failed.
			if res, apiErr := runDirectAPI(client, "download", "v0.0.0", data, target, digest, ""); apiErr == nil {
				return res, nil
			} else {
				lastErr = apiErr
			}
			continue
		}
		if err != nil {
			lastErr = err
			continue
		}
		if fmt.Sprintf("%x", sha256.Sum256(b)) != digest {
			lastErr = errors.New("下载校验失败，未安装")
			continue
		}
		return saveVerifiedZip(data, Result{Version: target, Digest: digest, Source: m.Name}, b)
	}
	if lastErr != nil && lastErr.Error() == "下载校验失败，未安装" {
		return Result{}, lastErr
	}
	return Result{}, errors.New("下载安装包失败，请切换下载源或检查网络后重试")
}

func saveVerifiedZip(data string, res Result, b []byte) (Result, error) {
	if fmt.Sprintf("%x", sha256.Sum256(b)) != res.Digest {
		return Result{}, errors.New("下载校验失败，未安装")
	}
	f, err := os.CreateTemp(data, ".download-")
	if err != nil {
		return Result{}, err
	}
	defer os.Remove(f.Name())
	_, err = f.Write(b)
	closeErr := f.Close()
	if err != nil || closeErr != nil {
		return Result{}, errors.New("保存失败，请检查剩余空间")
	}
	return res, os.Rename(f.Name(), filepath.Join(data, "update-"+res.Digest+".zip"))
}

var allowed = regexp.MustCompile(`^(_meta\.lua|main\.lua|COPYRIGHT\.txt|LICENSE|kremote_lib/[a-zA-Z0-9_]+\.(lua|svg)|runtime/(bin/kremote|config\.default\.json|kremote_ctl\.sh))$`)

func install(b []byte, root, target string) error {
	z, err := zip.NewReader(bytes.NewReader(b), int64(len(b)))
	if err != nil || len(z.File) > 128 {
		return errors.New("无效的 ZIP 文件")
	}
	parent := filepath.Dir(root)
	stage, err := os.MkdirTemp(parent, ".kremote-stage-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(stage)
	seen := map[string]bool{}
	remaining := int64(32 << 20)
	for _, entry := range z.File {
		if entry.FileInfo().IsDir() {
			continue
		}
		name, ok := strings.CutPrefix(entry.Name, plugin+"/")
		key := strings.ToLower(name)
		if !ok || !allowed.MatchString(name) || seen[key] || !entry.Mode().IsRegular() || entry.UncompressedSize64 > uint64(remaining) {
			return errors.New("安装包包含非法或重复文件")
		}
		seen[key] = true
		path := filepath.Join(stage, name)
		if err = os.MkdirAll(filepath.Dir(path), 0755); err != nil {
			return err
		}
		in, err := entry.Open()
		if err != nil {
			return err
		}
		out, err := os.OpenFile(path, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0755)
		if err != nil {
			in.Close()
			return err
		}
		size, err := io.Copy(out, io.LimitReader(in, remaining+1))
		in.Close()
		closeErr := out.Close()
		if err != nil || closeErr != nil || size < 1 || size > remaining {
			return errors.New("解压失败，请检查空间和安装包")
		}
		remaining -= size
	}
	for _, name := range []string{"LICENSE", "COPYRIGHT.txt", "main.lua", "_meta.lua", "kremote_lib/backend.lua", "kremote_lib/g9n9n.svg", "kremote_lib/remote_map.lua", "runtime/kremote_ctl.sh", "runtime/config.default.json", "runtime/bin/kremote"} {
		if !seen[strings.ToLower(name)] {
			return errors.New("安装包缺少 " + name)
		}
	}
	meta, err := os.ReadFile(filepath.Join(stage, "_meta.lua"))
	if err != nil || !bytes.Contains(meta, []byte(`version = "`+target[1:]+`"`)) {
		return errors.New("包内版本不匹配")
	}
	// A sibling without .koplugin is ignored by KOReader. Keep the previous
	// installation intact, including any legacy settings not migrated yet.
	backup := root + ".previous"
	if _, err := os.Stat(backup); err == nil {
		if marker, e := os.ReadFile(filepath.Join(backup, ".kremote-backup")); e != nil || string(marker) != "KRemote" {
			return errors.New("备份目录已被占用")
		}
		if err = os.RemoveAll(backup); err != nil {
			return err
		}
	}
	if err = os.Rename(root, backup); err != nil {
		return err
	}
	if err = os.Rename(stage, root); err != nil {
		if os.Rename(backup, root) != nil {
			return errors.New("请将 kremote.koplugin.previous 手动改回 kremote.koplugin")
		}
		return err
	}
	// Only rotate backups we created ourselves. A failed marker write keeps the backup protected.
	_ = os.WriteFile(filepath.Join(backup, ".kremote-backup"), []byte("KRemote"), 0600)
	return nil
}
