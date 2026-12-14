// Copyright (c) 2026 rollingshmily
// SPDX-License-Identifier: AGPL-3.0-only

package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"

	"kremote/internal/ble"
	"kremote/internal/daemon"
	"kremote/internal/laninput"
	"kremote/internal/mtk"
	"kremote/internal/update"
)

var Version = "v0.10.7"

func main() {
	guard := flag.Bool("lan-input-guard", false, "Manage a Kindle remote input listener on FD 3")
	remoteInput := flag.Bool("lan-input", false, "Receive a single local network edit over stdio")
	aiStdio := flag.Bool("ai-stdio", false, "Run a single reading AI request over standard input/output")
	modeDaemon := flag.Bool("daemon", false, "Run KRemote background daemon")
	modeCheckBT := flag.Bool("check-bt", false, "Probe PW6 /dev/stpbt and run HCI Reset hardware self-test")
	modeBTOff := flag.Bool("bt-off", false, "Power off Kindle Bluetooth radio safely without affecting Wi-Fi")
	modeBTRestore := flag.Bool("bt-restore", false, "Restore Amazon stock Bluetooth daemon (btmanagerd)")
	modeVersion := flag.Bool("version", false, "Print version")
	configPath := flag.String("config", defaultConfigPath(), "Path to config.json")
	updateMode := flag.String("update", "", "check, download, install or font")
	pluginDir := flag.String("plugin-dir", "", "KOReader plugin path")
	target := flag.String("target", "", "Expected release tag")
	digest := flag.String("digest", "", "Expected SHA-256")
	flag.Parse()
	if *guard {
		if err := laninput.RunGuard(); err != nil {
			fmt.Fprintln(os.Stderr, "[LAN]", err)
			os.Exit(1)
		}
		return
	}
	if *remoteInput {
		trace := os.Stderr
		if data := os.Getenv("KREMOTE_DATA_DIR"); data != "" {
			if f, err := os.OpenFile(filepath.Join(data, "lan-input.log"), os.O_APPEND|os.O_WRONLY, 0600); err == nil {
				defer f.Close()
				trace = f
			}
		}
		laninput.Run(os.Stdin, os.Stdout, trace)
		return
	}
	if *aiStdio {
		daemon.RunReadingChat(os.Stdin, os.Stdout)
		return
	}
	if *updateMode != "" {
		root, err := filepath.Abs(*pluginDir)
		data, e := filepath.Abs(filepath.Dir(*configPath))
		var out update.Result
		if err != nil || e != nil || *pluginDir == "" {
			out.Error = "找不到插件目录"
		} else {
			out, err = update.Run(*updateMode, Version, root, data, *target, *digest)
			if err != nil {
				out = update.Result{Error: err.Error()}
			}
		}
		json.NewEncoder(os.Stdout).Encode(out)
		if out.Error != "" {
			os.Exit(1)
		}
		return
	}

	if *modeVersion {
		fmt.Println("kremote", Version)
		return
	}

	if *modeBTOff {
		ctx, cancel := context.WithTimeout(context.Background(), 6*time.Second)
		defer cancel()
		logf := func(format string, args ...any) {
			fmt.Fprintf(os.Stderr, "%s "+format+"\n", append([]any{time.Now().Format("15:04:05")}, args...)...)
		}
		if err := mtk.PowerOffBT(ctx, mtk.Options{Logf: logf}); err != nil {
			logf("[BT] bt-off error: %v", err)
		}
		return
	}

	if *modeBTRestore {
		ctx, cancel := context.WithTimeout(context.Background(), 6*time.Second)
		defer cancel()
		logf := func(format string, args ...any) {
			fmt.Fprintf(os.Stderr, "%s "+format+"\n", append([]any{time.Now().Format("15:04:05")}, args...)...)
		}
		mtk.RestoreStockBT(ctx, mtk.Options{Logf: logf})
		return
	}

	if *modeCheckBT {
		runCheckBT(*configPath)
		return
	}

	if !*modeDaemon {
		flag.Usage()
		os.Exit(2)
	}

	cfg, err := daemon.LoadConfig(*configPath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "warning: load config %s: %v\n", *configPath, err)
	}
	d := daemon.NewDaemon(Version, *configPath, cfg)
	if err := d.Start(context.Background()); err != nil {
		fmt.Fprintf(os.Stderr, "fatal: start daemon: %v\n", err)
		os.Exit(1)
	}

	sigCh := make(chan os.Signal, 2)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	<-sigCh

	stopCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	d.Stop(stopCtx)
	cancel()
}

func defaultConfigPath() string {
	exe, err := os.Executable()
	if err == nil {
		return filepath.Join(filepath.Dir(exe), "config.json")
	}
	return "/tmp/kremote_run/config.json"
}

func runCheckBT(configPath string) {
	cfg, _ := daemon.LoadConfig(configPath)
	probe := mtk.Probe(mtk.Options{})
	out := map[string]any{
		"probe": probe,
	}

	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()

	logs := make([]string, 0, 8)
	logf := func(format string, args ...any) {
		logs = append(logs, fmt.Sprintf(format, args...))
	}

	finishBT := func() {
		fCtx, fCancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer fCancel()
		if cfg.RestoreStockBTOnExit {
			mtk.RestoreStockBT(fCtx, mtk.Options{Logf: logf})
		} else {
			_ = mtk.PowerOffBT(fCtx, mtk.Options{Logf: logf})
		}
	}

	tr, err := mtk.OpenTransport(ctx, mtk.Options{
		DisableStockBTUI: !cfg.RestoreStockBTOnExit,
		Logf:             logf,
	})
	if err != nil {
		out["hci_ok"] = false
		out["error"] = err.Error()
		out["logs"] = logs
		_ = json.NewEncoder(os.Stdout).Encode(out)
		os.Exit(1)
	}

	hci := ble.NewHCI(tr, logf)
	if err := hci.Init(ctx); err != nil {
		_ = hci.Close()
		finishBT()
		out["hci_ok"] = false
		out["error"] = err.Error()
		out["logs"] = logs
		_ = json.NewEncoder(os.Stdout).Encode(out)
		os.Exit(1)
	}
	out["hci_ok"] = true
	out["local_bt_addr"] = hci.LocalAddr().String()
	_ = hci.Close()
	finishBT()
	out["logs"] = logs

	enc := json.NewEncoder(os.Stdout)
	enc.SetIndent("", "  ")
	_ = enc.Encode(out)
}
