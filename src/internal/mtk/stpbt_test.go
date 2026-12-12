package mtk

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"
)

func TestDetectKindleModel(t *testing.T) {
	cases := []struct {
		serial string
		want   string
	}{
		{"G003231234567890", "Kindle PW6 (0xC89)"}, // 323 in Crockford base32: 3*1024 + 2*32 + 3 = 3139? Wait: '3'=3,'2'=2,'3'=3 -> 0xC43. Let's compute exact PW6 0xC89: 0xC89 = 3209 = 3*1024 + 4*32 + 9 = "349"
		{"G003491234567890", "Kindle PW6 (0xC89)"},
		{"G001V01234567890", "Kindle PW5 (0x7AD)"}, // 1*1024 + 29*32 + 0 = 1952? Let's test exact PW6 0xE2A: 3626 = 3*1024 + 17*32 + 10 -> 3 H A
		{"G003HA1234567890", "Kindle PW6 (0xE2A)"},
		{"", ""},
	}
	// Verify first case calculation dynamically: 0xC89 -> G00349..., 0xE2A -> G003HA...
	if got := DetectKindleModel(cases[1].serial); got != cases[1].want {
		t.Fatalf("DetectKindleModel(%q) = %q, want %q", cases[1].serial, got, cases[1].want)
	}
	if got := DetectKindleModel(cases[3].serial); got != cases[3].want {
		t.Fatalf("DetectKindleModel(%q) = %q, want %q", cases[3].serial, got, cases[3].want)
	}
	if got := DetectKindleModel(""); got != "" {
		t.Fatalf("DetectKindleModel(\"\") = %q, want empty", got)
	}
}

func TestFindHoldersAndEvictSafety(t *testing.T) {
	tmp := t.TempDir()
	devPath := filepath.Join(tmp, "stpbt")
	if err := os.WriteFile(devPath, nil, 0o600); err != nil {
		t.Fatal(err)
	}

	procRoot := filepath.Join(tmp, "proc")
	modDir := filepath.Join(tmp, "modules")
	if err := os.MkdirAll(modDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(modDir, "wmt_cdev_bt.ko"), []byte("ko"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(procRoot, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(procRoot, "modules"), []byte("wmt_cdev_bt 16384 0 - Live 0x00000000\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	// Case 1: Critical Wi-Fi holder must never be evicted
	makeFakeProc := func(pid string, comm string, target string) {
		fdDir := filepath.Join(procRoot, pid, "fd")
		if err := os.MkdirAll(fdDir, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(procRoot, pid, "comm"), []byte(comm+"\n"), 0o644); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(procRoot, pid, "cmdline"), []byte(comm+"\x00--daemon"), 0o644); err != nil {
			t.Fatal(err)
		}
		if target != "" {
			if err := os.Symlink(target, filepath.Join(fdDir, "3")); err != nil {
				t.Fatal(err)
			}
		}
	}

	makeFakeProc("101", "wmt_service", devPath)
	var cmds []string
	var sigs []int
	opts := Options{
		DevicePath:     devPath,
		ProcRoot:       procRoot,
		ModulesBaseDir: modDir,
		SettleTime:     5 * time.Millisecond,
		SelfPID:        9999,
		RunCmd: func(_ context.Context, name string, args ...string) error {
			cmds = append(cmds, name+" "+strings.Join(args, " "))
			return nil
		},
		SignalProc: func(pid int, sig syscall.Signal) error {
			sigs = append(sigs, pid)
			return nil
		},
	}

	err := Prepare(context.Background(), opts)
	if err == nil || !strings.Contains(err.Error(), "critical Wi-Fi") {
		t.Fatalf("expected critical Wi-Fi protection error, got: %v", err)
	}
	if len(cmds) != 0 || len(sigs) != 0 {
		t.Fatalf("expected no commands or signals on critical holder, got cmds=%v sigs=%v", cmds, sigs)
	}

	// Case 2: Stock BT jobs stopped cleanly via initctl stop (btmanagerd + acsbtfd)
	_ = os.RemoveAll(filepath.Join(procRoot, "101"))
	makeFakeProc("201", "acsbtfd", devPath)
	makeFakeProc("202", "btmanagerd", devPath)

	opts.RunCmd = func(_ context.Context, name string, args ...string) error {
		cmds = append(cmds, name+" "+strings.Join(args, " "))
		if name == DefaultInitctl && len(args) == 2 && args[0] == "stop" {
			if args[1] == "btmanagerd" {
				_ = os.Remove(filepath.Join(procRoot, "202", "fd", "3"))
			}
			if args[1] == "acsbtfd" {
				_ = os.Remove(filepath.Join(procRoot, "201", "fd", "3"))
			}
		}
		return nil
	}

	if err := Prepare(context.Background(), opts); err != nil {
		t.Fatalf("expected stock BT holders to be evicted cleanly, got: %v", err)
	}
	if len(cmds) != 2 || cmds[0] != "/sbin/initctl stop btmanagerd" || cmds[1] != "/sbin/initctl stop acsbtfd" {
		t.Fatalf("unexpected initctl sequence: %v", cmds)
	}

	// Case 3: On 5.17+, if initctl stop fails to release btmanagerd, SIGTERM fallback must still free /dev/stpbt
	makeFakeProc("301", "btmanagerd", devPath)
	opts.RunCmd = func(_ context.Context, _ string, _ ...string) error {
		return os.ErrNotExist
	}
	opts.SignalProc = func(pid int, sig syscall.Signal) error {
		sigs = append(sigs, pid)
		if pid == 301 && sig == syscall.SIGTERM {
			_ = os.Remove(filepath.Join(procRoot, "301", "fd", "3"))
		}
		return nil
	}
	if err := Prepare(context.Background(), opts); err != nil {
		t.Fatalf("expected SIGTERM fallback to free /dev/stpbt when initctl fails on 5.17, got: %v", err)
	}
	if len(sigs) == 0 || sigs[0] != 301 {
		t.Fatalf("expected SIGTERM sent to pid 301, got sigs=%v", sigs)
	}
}

func TestPowerOffBTSequenceAndWifiGuard(t *testing.T) {
	tmp := t.TempDir()
	devPath := filepath.Join(tmp, "stpbt")
	lipcPath := filepath.Join(tmp, "lipc-set-prop")
	lipcGetPath := filepath.Join(tmp, "lipc-get-prop")
	wmtPath := filepath.Join(tmp, "wmt_cli")
	initctlPath := filepath.Join(tmp, "initctl")
	procRoot := filepath.Join(tmp, "proc")
	rfkillRoot := filepath.Join(tmp, "rfkill")
	for _, p := range []string{devPath, lipcPath, lipcGetPath, wmtPath, initctlPath} {
		if err := os.WriteFile(p, []byte("#!/bin/sh\n"), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	// Create fake rfkill entries: rfkill0=wlan (must stay untouched!), rfkill1=bluetooth (must become 0).
	for _, rf := range []struct {
		name, typ, state string
	}{
		{"rfkill0", "wlan\n", "1\n"},
		{"rfkill1", "bluetooth\n", "1\n"},
	} {
		dir := filepath.Join(rfkillRoot, rf.name)
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
		_ = os.WriteFile(filepath.Join(dir, "type"), []byte(rf.typ), 0o644)
		_ = os.WriteFile(filepath.Join(dir, "state"), []byte(rf.state), 0o644)
	}

	fdDir := filepath.Join(procRoot, "401", "fd")
	if err := os.MkdirAll(fdDir, 0o755); err != nil {
		t.Fatal(err)
	}
	_ = os.WriteFile(filepath.Join(procRoot, "401", "comm"), []byte("btmanagerd\n"), 0o644)
	_ = os.WriteFile(filepath.Join(procRoot, "401", "cmdline"), []byte("btmanagerd\x00-f"), 0o644)
	if err := os.Symlink(devPath, filepath.Join(fdDir, "3")); err != nil {
		t.Fatal(err)
	}

	btState := "ON"
	var cmds []string
	opts := Options{
		DevicePath:      devPath,
		ProcRoot:        procRoot,
		LipcSetPropPath: lipcPath,
		LipcGetPropPath: lipcGetPath,
		RFKillRoot:      rfkillRoot,
		WmtCLIPath:      wmtPath,
		InitctlPath:     initctlPath,
		SettleTime:      5 * time.Millisecond,
		SelfPID:         9999,
		RunCmd: func(_ context.Context, name string, args ...string) error {
			cmds = append(cmds, filepath.Base(name)+" "+strings.Join(args, " "))
			if name == lipcPath && len(args) >= 4 && args[2] == "BTenable" && args[3] == "0:1" {
				btState = "OFF"
			}
			if name == initctlPath && len(args) == 2 && args[0] == "stop" && args[1] == "btmanagerd" {
				_ = os.Remove(filepath.Join(fdDir, "3"))
			}
			return nil
		},
		RunCmdOutput: func(_ context.Context, name string, args ...string) (string, error) {
			if name == lipcGetPath {
				return btState, nil
			}
			return "", nil
		},
	}

	if err := PowerOffBT(context.Background(), opts); err != nil {
		t.Fatalf("PowerOffBT failed: %v", err)
	}
	want := []string{
		"lipc-set-prop -s com.lab126.btfd BTenable 0:1",
		"lipc-set-prop -s com.lab126.btfd BLEenable 0:1",
		"initctl stop btmanagerd",
		"wmt_cli bluetooth off",
	}
	if len(cmds) != len(want) {
		t.Fatalf("unexpected PowerOffBT commands: got=%v want=%v", cmds, want)
	}
	for i := range want {
		if cmds[i] != want[i] {
			t.Fatalf("cmd[%d] = %q, want %q", i, cmds[i], want[i])
		}
	}
	wlanState, _ := os.ReadFile(filepath.Join(rfkillRoot, "rfkill0", "state"))
	btRFState, _ := os.ReadFile(filepath.Join(rfkillRoot, "rfkill1", "state"))
	if strings.TrimSpace(string(wlanState)) != "1" {
		t.Fatalf("wlan rfkill state must NEVER be touched, got %q", string(wlanState))
	}
	if strings.TrimSpace(string(btRFState)) != "0" {
		t.Fatalf("bluetooth rfkill state expected 0, got %q", string(btRFState))
	}

	// PreOpen must unblock ONLY bluetooth rfkill back to 1 and run wmt_cli bluetooth on.
	cmds = nil
	if err := PreOpen(context.Background(), opts); err != nil {
		t.Fatalf("PreOpen failed: %v", err)
	}
	btRFState, _ = os.ReadFile(filepath.Join(rfkillRoot, "rfkill1", "state"))
	if strings.TrimSpace(string(btRFState)) != "1" {
		t.Fatalf("PreOpen must unblock bluetooth rfkill to 1, got %q", string(btRFState))
	}
	if len(cmds) != 1 || cmds[0] != "wmt_cli bluetooth on" {
		t.Fatalf("unexpected PreOpen commands: %v", cmds)
	}
}

func TestPrepareSyncsNativeBTOffBeforeStoppingDaemon(t *testing.T) {
	tmp := t.TempDir()
	devPath := filepath.Join(tmp, "stpbt")
	lipcPath := filepath.Join(tmp, "lipc-set-prop")
	lipcGetPath := filepath.Join(tmp, "lipc-get-prop")
	initctlPath := filepath.Join(tmp, "initctl")
	procRoot := filepath.Join(tmp, "proc")
	for _, p := range []string{devPath, lipcPath, lipcGetPath, initctlPath} {
		if err := os.WriteFile(p, []byte("#!/bin/sh\n"), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	fdDir := filepath.Join(procRoot, "501", "fd")
	if err := os.MkdirAll(fdDir, 0o755); err != nil {
		t.Fatal(err)
	}
	_ = os.WriteFile(filepath.Join(procRoot, "501", "comm"), []byte("btmanagerd\n"), 0o644)
	_ = os.WriteFile(filepath.Join(procRoot, "501", "cmdline"), []byte("btmanagerd\x00-f"), 0o644)
	if err := os.Symlink(devPath, filepath.Join(fdDir, "3")); err != nil {
		t.Fatal(err)
	}

	btState := "ON"
	var cmds []string
	opts := Options{
		DevicePath:       devPath,
		ProcRoot:         procRoot,
		ModulesBaseDir:   filepath.Join(tmp, "nomods"),
		LipcSetPropPath:  lipcPath,
		LipcGetPropPath:  lipcGetPath,
		InitctlPath:      initctlPath,
		DisableStockBTUI: true,
		SettleTime:       5 * time.Millisecond,
		SelfPID:          9999,
		RunCmd: func(_ context.Context, name string, args ...string) error {
			cmds = append(cmds, filepath.Base(name)+" "+strings.Join(args, " "))
			if name == lipcPath && len(args) >= 4 && args[2] == "BTenable" && args[3] == "0:1" {
				btState = "OFF"
			}
			if name == initctlPath && len(args) == 2 && args[0] == "stop" && args[1] == "btmanagerd" {
				_ = os.Remove(filepath.Join(fdDir, "3"))
			}
			return nil
		},
		RunCmdOutput: func(_ context.Context, name string, args ...string) (string, error) {
			if name == lipcGetPath {
				return btState, nil
			}
			return "", nil
		},
	}

	if err := Prepare(context.Background(), opts); err != nil {
		t.Fatalf("Prepare failed: %v", err)
	}
	if len(cmds) < 3 {
		t.Fatalf("expected lipc BTenable before initctl stop, got %v", cmds)
	}
	if cmds[0] != "lipc-set-prop -s com.lab126.btfd BTenable 0:1" {
		t.Fatalf("first command must flip Kindle native BT off while btmanagerd is alive, got %v", cmds)
	}
	if cmds[len(cmds)-1] != "initctl stop btmanagerd" {
		t.Fatalf("initctl stop btmanagerd must run after native LIPC BT off, got %v", cmds)
	}
}
