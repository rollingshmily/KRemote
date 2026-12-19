// Copyright (c) 2026 rollingshmily
// SPDX-License-Identifier: AGPL-3.0-only

package update

import (
	"archive/tar"
	"archive/zip"
	"compress/flate"
	"compress/gzip"
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
)

// Only pinned open-source releases. No user-supplied URLs, filenames or tokens.
type fontAsset struct {
	name, url, sha string
	size           int64
}
type fontPackage struct {
	license, font   fontAsset
	archive, notice *fontAsset
	deflateOffset   int64 // Nonzero for a pinned raw DEFLATE member inside a large ZIP.
}

var fonts = map[string]fontPackage{
	"wenkai": {
		license: fontAsset{"LXGWWenKai-OFL.txt", "https://raw.githubusercontent.com/lxgw/LxgwWenKai/v1.530/OFL.txt",
			"1a25e35da1031c6c3436fde545bb9cb5aca954e9873afe510c834b8b79bd21a0", 5171},
		font: fontAsset{"LXGWWenKai-Regular.ttf", "https://github.com/lxgw/LxgwWenKai/releases/download/v1.530/LXGWWenKai-Regular.ttf",
			"2d73eea94ad808999d90c0000c239a84a33b09d4bc6ab6c5b8bbf1eda8a7fc8b", 25928940},
	},
	"noto-serif-sc": {
		license: fontAsset{"NotoSerifCJKsc-LICENSE.txt", "https://raw.githubusercontent.com/notofonts/noto-cjk/Serif2.003/Serif/LICENSE",
			"6a73f9541c2de74158c0e7cf6b0a58ef774f5a780bf191f2d7ec9cc53efe2bf2", 4301},
		font: fontAsset{"NotoSerifCJKsc-Regular.otf", "https://raw.githubusercontent.com/notofonts/noto-cjk/Serif2.003/Serif/OTF/SimplifiedChinese/NotoSerifCJKsc-Regular.otf",
			"2a2eae2628df83556c54018c41e20fa532c1b862c5256ae8b3f23feb918d12ca", 24543080},
	},
	"zhuque": {
		license: fontAsset{"ZhuqueFangsong-OFL.txt", "https://raw.githubusercontent.com/TrionesType/zhuque/v0.212/LICENSE.txt",
			"66cc01ad4df62fca6936431a426104cb32a52ce8da49de9a7d643e02d7659043", 4389},
		archive: &fontAsset{"ZhuqueFangsong-v0.212.zip", "https://github.com/TrionesType/zhuque/releases/download/v0.212/ZhuqueFangsong-v0.212.zip",
			"bb8b661a7643d2296a72d9d10530a00949419c4e527fb61783f73c2ba1a8c062", 5743932},
		font: fontAsset{"ZhuqueFangsong-Regular.ttf", "", "558c62730844fe54ba220146ed62f859d4e2880188d92d985f8921c6e3743bc4", 8824084},
	},
	"wenkai-screen": {
		license: fontAsset{"LXGWWenKaiScreen-OFL.txt", "https://raw.githubusercontent.com/lxgw/LxgwWenKai-Screen/v1.530/OFL.txt",
			"ba38832f9d7e0ad601a1ab90d58f251ba957532885ef80dca050a611962fd8b6", 6027},
		font: fontAsset{"LXGWWenKaiScreen.ttf", "https://github.com/lxgw/LxgwWenKai-Screen/releases/download/v1.530/LXGWWenKaiScreen.ttf",
			"abd13364163e3cd84372b333f2fdcee9efb848634668f1c0ce5788dcd059ee61", 26095590},
	},
	"source-han-sans-sc": {
		license: fontAsset{"SourceHanSansSC-LICENSE.txt", "https://raw.githubusercontent.com/adobe-fonts/source-han-sans/a4f7cf94edfb9d7ffbdfc4841de276358bd7e0f2/LICENSE.txt",
			"fcac737e761ec63dbfbdce11030a1780161920d80315edba9c8beff1c2bac5a2", 4463},
		font: fontAsset{"SourceHanSansSC-Regular.otf", "https://raw.githubusercontent.com/adobe-fonts/source-han-sans/a4f7cf94edfb9d7ffbdfc4841de276358bd7e0f2/OTF/SimplifiedChinese/SourceHanSansSC-Regular.otf",
			"f1d8611151880c6c336aabeac4640ef434fa13cbfbf1ffe82d0a71b2a5637256", 16529832},
	},
	"wqy-microhei": {
		archive: &fontAsset{"wqy-microhei.tar.gz", "https://deb.debian.org/debian/pool/main/f/fonts-wqy-microhei/fonts-wqy-microhei_0.2.0-beta.orig.tar.gz",
			"2802ac8023aa36a66ea6e7445854e3a078d377ffff42169341bd237871f7213e", 2418536},
		license: fontAsset{"wqy-microhei-Apache2.txt", "", "1c19d8eb506a0e9d501d882fc9fe94eca99bc7b2f69f5e64fa79b7ec48cee54d", 10319},
		notice:  &fontAsset{"wqy-microhei-README.txt", "", "9b1f9a3d90f88041387700498296fc89d6d600d0ebc9b6258c119dd192eaf6b9", 20027},
		font:    fontAsset{"wqy-microhei.ttc", "", "e4bca8df123ce01b104780f576ea1a58b9a5ff1662a91124b6d3180cb6c88212", 5177387},
	},
	"smiley-sans": {
		license: fontAsset{"SmileySans-OFL.txt", "https://raw.githubusercontent.com/atelier-anchor/smiley-sans/v2.0.1/LICENSE",
			"9401f4050f1b66c26b6ccdc8b0e14a3c1cc37aac122eda84386f25854a9bec72", 4422},
		archive: &fontAsset{"smiley-sans-v2.0.1.zip", "https://github.com/atelier-anchor/smiley-sans/releases/download/v2.0.1/smiley-sans-v2.0.1.zip",
			"299c0be6c960ae37361762eca76f7d0cd516615435bb96c0d4b98a1e70178a07", 5781344},
		font: fontAsset{"SmileySans-Oblique.ttf", "", "b447d7e781f08bc95c4c9f23ba71ed2b8ebb639aa7184485c71c4ca5afcd25c4", 2629764},
	},
	"sarasa-ui-sc": {
		license: fontAsset{"SarasaUiSC-LICENSE.txt", "https://raw.githubusercontent.com/be5invis/Sarasa-Gothic/v1.0.44/LICENSE",
			"32c932e0dbae4f6e6386964bbc2d04178707665a05ca65cf636241af13d50a53", 4702},
		// Pin the compressed payload as well as the TTF. Recompute the offset
		// from the ZIP local header (including name and extra) on each upgrade.
		deflateOffset: 585104547,
		archive: &fontAsset{"SarasaUiSC-Regular.deflate", "https://github.com/be5invis/Sarasa-Gothic/releases/download/v1.0.44/SarasaUi-TTF-1.0.44.zip",
			"e5e3cf6c1b88d3e43b7907313b4cc8d5424068da6e3658766394ea6a59c6ae80", 12108816},
		font: fontAsset{"SarasaUiSC-Regular.ttf", "", "d353d39e948f6f826a9db6cf86ee93a68c435fc7133c33fbf29ff9d0e2edd2c0", 24049996},
	},
}

func installFont(client *http.Client, root, id string) (Result, error) {
	return installFontWithMirrors(client, []Mirror{DirectMirror}, root, id)
}

func installFontWithMirrors(client *http.Client, mirrors []Mirror, root, id string) (Result, error) {
	pkg, ok := fonts[id]
	if !ok {
		return Result{}, errors.New("未知的字体")
	}
	plugins := filepath.Dir(root)
	dir := filepath.Join(filepath.Dir(plugins), "fonts")
	st, err := os.Stat(dir)
	if filepath.Base(plugins) != "plugins" || err != nil || !st.IsDir() {
		return Result{}, errors.New("找不到 KOReader 的 fonts 目录，请检查插件安装位置。")
	}
	src, err := downloadFontWithMirrors(client, mirrors, dir, pkg)
	if err != nil {
		return Result{}, err
	}
	return Result{Font: id, Source: src}, nil
}

func downloadFont(client *http.Client, dir string, pkg fontPackage) error {
	_, err := downloadFontWithMirrors(client, []Mirror{DirectMirror}, dir, pkg)
	return err
}

func downloadFontWithMirrors(client *http.Client, mirrors []Mirror, dir string, pkg fontPackage) (string, error) {
	if _, err := os.Lstat(filepath.Join(dir, pkg.font.name)); !os.IsNotExist(err) {
		return "", fmt.Errorf("已有同名文件或无法访问 %s，未覆盖原文件。", pkg.font.name)
	}
	// If a user removed just the font, reuse only unchanged license files.
	var pending []fontAsset
	for _, doc := range []*fontAsset{&pkg.license, pkg.notice} {
		if doc == nil {
			continue
		}
		file := filepath.Join(dir, doc.name)
		existing, err := os.Lstat(file)
		if os.IsNotExist(err) {
			pending = append(pending, *doc)
			continue
		}
		if err != nil || !existing.Mode().IsRegular() || existing.Size() != doc.size {
			return "", errors.New("许可文件同名冲突，未覆盖原文件。")
		}
		b, err := os.ReadFile(file)
		if err != nil || fmt.Sprintf("%x", sha256.Sum256(b)) != doc.sha {
			return "", errors.New("许可文件同名冲突，未覆盖原文件。")
		}
	}
	stage, err := os.MkdirTemp(dir, ".download-")
	if err != nil {
		return "", errors.New("无法写入 KOReader 字体目录。")
	}
	defer os.RemoveAll(stage)
	var usedSource string
	for _, doc := range pending {
		if doc.url == "" {
			continue
		} // Included in the verified archive.
		src, err := fetchFontAssetWithMirrors(client, mirrors, stage, doc, 0)
		if err != nil {
			return "", err
		}
		usedSource = src
	}
	if pkg.archive != nil {
		src, err := fetchFontAssetWithMirrors(client, mirrors, stage, *pkg.archive, pkg.deflateOffset)
		if err != nil {
			return "", err
		}
		usedSource = src
		if err := extractFont(stage, pkg); err != nil {
			return "", err
		}
	} else {
		src, err := fetchFontAssetWithMirrors(client, mirrors, stage, pkg.font, 0)
		if err != nil {
			return "", err
		}
		usedSource = src
	}
	// FAT on Kindle does not support hard links. Publish exclusively so a
	// concurrent download or a user's own file can never be overwritten.
	for _, doc := range pending {
		if err := publishAsset(stage, dir, doc); err != nil {
			return "", err
		}
	}
	if err := publishAsset(stage, dir, pkg.font); err != nil {
		return "", err
	}
	return usedSource, nil
}

func publishAsset(stage, dir string, a fontAsset) error {
	in, err := os.Open(filepath.Join(stage, a.name))
	if err != nil {
		return errors.New("无法读取已下载的文件。")
	}
	defer in.Close()
	dst := filepath.Join(dir, a.name)
	out, err := os.OpenFile(dst, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0644)
	if err != nil {
		return fmt.Errorf("无法创建 %s，请检查同名文件或写入权限。", a.name)
	}
	n, err := io.Copy(out, in)
	closeErr := out.Close()
	if err != nil || closeErr != nil || n != a.size {
		os.Remove(dst)
		return errors.New("安装字体失败，请检查剩余空间。")
	}
	return nil
}

func extractFont(stage string, pkg fontPackage) error {
	archive := filepath.Join(stage, pkg.archive.name)
	if pkg.deflateOffset > 0 {
		f, err := os.Open(archive)
		if err != nil {
			return errors.New("字体压缩数据无法打开。")
		}
		defer f.Close()
		r := flate.NewReader(f)
		defer r.Close()
		return verifyAsset(stage, pkg.font, r)
	}
	if strings.HasSuffix(archive, ".tar.gz") {
		return extractMicroHei(stage, archive, pkg)
	}
	z, err := zip.OpenReader(archive)
	if err != nil {
		return errors.New("字体压缩包无法打开。")
	}
	defer z.Close()
	// Open only the expected regular font, never extract arbitrary paths.
	r, err := z.Open(pkg.font.name)
	if err != nil {
		return errors.New("压缩包中没有找到字体文件。")
	}
	defer r.Close()
	return verifyAsset(stage, pkg.font, r)
}

// Debian mirrors the original Micro Hei tarball. Keep the TTC intact and
// include the upstream copyright notices alongside the Apache 2.0 license.
func extractMicroHei(stage, archive string, pkg fontPackage) error {
	if pkg.notice == nil {
		return errors.New("缺少微米黑版权说明。")
	}
	f, err := os.Open(archive)
	if err != nil {
		return errors.New("字体压缩包无法打开。")
	}
	defer f.Close()
	gz, err := gzip.NewReader(f)
	if err != nil {
		return errors.New("字体压缩包损坏。")
	}
	defer gz.Close()
	want := map[string]fontAsset{
		"wqy-microhei/wqy-microhei.ttc":    pkg.font,
		"wqy-microhei/LICENSE_Apache2.txt": pkg.license,
		"wqy-microhei/README.txt":          *pkg.notice,
	}
	tr := tar.NewReader(io.LimitReader(gz, 8<<20))
	for len(want) > 0 {
		h, err := tr.Next()
		if err != nil {
			return errors.New("字体压缩包不完整。")
		}
		asset, ok := want[h.Name]
		if !ok {
			continue
		}
		if h.Typeflag != tar.TypeReg || h.Size != asset.size {
			return errors.New("字体压缩包内容有误。")
		}
		if err := verifyAsset(stage, asset, tr); err != nil {
			return err
		}
		delete(want, h.Name)
	}
	return nil
}

func fetchFontAssetWithMirrors(client *http.Client, mirrors []Mirror, stage string, a fontAsset, offset int64) (string, error) {
	candidates := candidateAssetURLs(mirrors, a.url)
	var lastErr error
	for _, cand := range candidates {
		err := fetchSingleFontURL(client, stage, a, cand.url, offset)
		if err == nil {
			return cand.source, nil
		}
		lastErr = err
	}
	if lastErr != nil {
		return "", lastErr
	}
	return "", errors.New("无法访问字体下载源，请检查网络和系统时间。")
}

func fetchSingleFontURL(client *http.Client, stage string, a fontAsset, targetURL string, offset int64) error {
	req, err := http.NewRequest(http.MethodGet, targetURL, nil)
	if err != nil {
		return errors.New("字体下载地址无效。")
	}
	var span string
	if offset > 0 {
		span = fmt.Sprintf("%d-%d", offset, offset+a.size-1)
		req.Header.Set("Range", "bytes="+span)
		req.Header.Set("Accept-Encoding", "identity")
	}
	resp, err := client.Do(req)
	if err != nil {
		return errors.New("无法访问字体下载源，请检查网络和系统时间。")
	}
	defer resp.Body.Close()
	if offset > 0 && resp.StatusCode == http.StatusOK {
		return errors.New("当前网络不支持分段下载，已停止以免下载整套字体。请换个网络重试。")
	}
	if offset > 0 && resp.StatusCode == http.StatusPartialContent {
		if !strings.HasPrefix(resp.Header.Get("Content-Range"), "bytes "+span+"/") {
			return errors.New("字体下载范围不符，请重试。")
		}
	} else if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("字体下载源返回 HTTP %d，请稍后重试。", resp.StatusCode)
	}
	return verifyAsset(stage, a, resp.Body)
}

func verifyAsset(stage string, a fontAsset, r io.Reader) error {
	dst := filepath.Join(stage, a.name)
	f, err := os.OpenFile(dst, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		return errors.New("无法写入字体目录。")
	}
	h := sha256.New()
	n, err := io.Copy(io.MultiWriter(f, h), io.LimitReader(r, a.size+1))
	closeErr := f.Close()
	if err != nil || closeErr != nil {
		os.Remove(dst)
		return errors.New("下载中断，请检查网络和剩余空间。")
	}
	if n != a.size || fmt.Sprintf("%x", h.Sum(nil)) != a.sha {
		os.Remove(dst)
		return fmt.Errorf("%s 校验失败，未安装字体。", a.name)
	}
	return nil
}
