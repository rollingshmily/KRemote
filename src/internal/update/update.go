// Package update checks the official GitHub release. The reader starts a temporary
// copy of the binary, so updating the plugin does not overwrite the running file.
package update

import (
	"archive/zip"
	"bytes"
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
	req.Header.Del("Authorization")
	host := req.URL.Hostname()
	if len(via) > 4 || req.URL.Scheme != "https" || !(host == "github.com" || strings.HasSuffix(host, ".githubusercontent.com")) {
		return errors.New("unexpected download redirect")
	}
	return nil
}

// Run separates cancellable network operations from the final local swap.
func Run(mode, current, root, data, target, digest string) (Result, error) {
	client := &http.Client{Timeout: 60 * time.Second, CheckRedirect: redirect}
	if mode == "font" {
		client.Timeout = 3 * time.Minute
	}
	return run(client, mode, current, root, data, target, digest)
}
func run(client *http.Client, mode, current, root, data, target, digest string) (Result, error) {
	var result Result
	if !filepath.IsAbs(root) || filepath.Base(root) != plugin || !filepath.IsAbs(data) {
		return result, errors.New("插件路径无效")
	}
	if mode == "font" {
		return installFont(client, root, target)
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
	raw, err := get(client, "/latest", token, 1<<20)
	if err != nil {
		return result, err
	}
	var r release
	if json.Unmarshal(raw, &r) != nil || r.Draft || r.Prerelease || !tag.MatchString(r.Tag) {
		return result, errors.New("正式版信息无效")
	}
	if mode == "check" && !newer(r.Tag, current) {
		return Result{Version: current}, nil
	}
	name := "Kindle_KRemote_KOReader_" + r.Tag + ".zip"
	for _, asset := range r.Assets {
		if asset.Name != name || asset.ID <= 0 {
			continue
		}
		sum := strings.TrimPrefix(asset.Digest, "sha256:")
		if _, err := hex.DecodeString(sum); err != nil || len(sum) != 64 || asset.Digest != "sha256:"+sum {
			return result, errors.New("缺少可信的 SHA-256 校验值")
		}
		notes, _, _ := strings.Cut(r.Body, "[对应版本源码](")
		result = Result{Version: r.Tag, Notes: strings.TrimSpace(notes), Digest: sum}
		if mode == "check" {
			return result, nil
		}
		if r.Tag != target || digest != sum {
			return result, errors.New("版本已变化，请重新检查更新")
		}
		b, err := get(client, fmt.Sprintf("/assets/%d", asset.ID), token, maxZip)
		if err != nil {
			return result, err
		}
		if fmt.Sprintf("%x", sha256.Sum256(b)) != sum {
			return result, errors.New("下载校验失败，未安装")
		}
		f, err := os.CreateTemp(data, ".download-")
		if err != nil {
			return result, err
		}
		defer os.Remove(f.Name())
		_, err = f.Write(b)
		closeErr := f.Close()
		if err != nil || closeErr != nil {
			return result, errors.New("保存失败，请检查剩余空间")
		}
		return result, os.Rename(f.Name(), filepath.Join(data, "update-"+sum+".zip"))
	}
	return result, errors.New("正式版没有 Kindle 安装包")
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
