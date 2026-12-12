package mtk

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

const (
	DefaultDevicePath  = "/dev/stpbt"
	DefaultWmtCLI      = "/usr/bin/wmt_cli"
	DefaultInitctl     = "/sbin/initctl"
	DefaultInsmod      = "/sbin/insmod"
	DefaultLipcSetProp = "/usr/bin/lipc-set-prop"
	DefaultLipcGetProp = "/usr/bin/lipc-get-prop"
	DefaultRFKillRoot  = "/sys/class/rfkill"
	DefaultUSIDPath    = "/proc/usid"
)

var DefaultModulePatterns = []string{
	"wmt_cdev_bt.ko",
	"bt_drv.ko",
}

// CriticalComms are shared Wi-Fi / CONSYS combo processes.
// Killing or stopping them will drop Wi-Fi on MediaTek Kindles. Never touch them.
var CriticalComms = map[string]bool{
	"wmt_service": true,
	"mtk_wmtd":    true,
	"wifid":       true,
	"wifim":       true,
	"stp_main":    true,
	"mtk_stp_psm": true,
	"connfem":     true,
}

// StockBTJobs are Amazon's stock Bluetooth upstart jobs that respawn if SIGKILLed.
var StockBTJobs = map[string]bool{
	"acsbtfd":    true,
	"btmanagerd": true,
	"bluetoothd": true,
}

// HolderInfo describes a process holding an open fd to the BT device node.
type HolderInfo struct {
	PID     int
	Comm    string
	Cmdline string
	Exe     string
	UID     int
}

func (h HolderInfo) String() string {
	comm := h.Comm
	if comm == "" {
		comm = "?"
	}
	exe := h.Exe
	if exe == "" {
		exe = "?"
	}
	return fmt.Sprintf("pid=%d comm=%s uid=%d exe=%s cmd=%q", h.PID, comm, h.UID, exe, h.Cmdline)
}

// Options allows overriding system paths and command runners (primarily for tests).
type Options struct {
	DevicePath       string
	ProcRoot         string
	ModulesBaseDir   string
	KernelRelease    string
	WmtCLIPath       string
	InitctlPath      string
	InsmodPath       string
	LipcSetPropPath  string
	LipcGetPropPath  string
	RFKillRoot       string
	USIDPath         string
	DisableStockBTUI bool
	SettleTime       time.Duration
	SelfPID          int
	Logf             func(format string, args ...any)
	RunCmd           func(ctx context.Context, name string, args ...string) error
	RunCmdOutput     func(ctx context.Context, name string, args ...string) (string, error)
	SignalProc       func(pid int, sig syscall.Signal) error
}

func (o *Options) withDefaults() Options {
	out := *o
	if out.DevicePath == "" {
		out.DevicePath = DefaultDevicePath
	}
	if out.ProcRoot == "" {
		out.ProcRoot = "/proc"
	}
	if out.WmtCLIPath == "" {
		out.WmtCLIPath = DefaultWmtCLI
	}
	if out.InitctlPath == "" {
		out.InitctlPath = DefaultInitctl
	}
	if out.InsmodPath == "" {
		out.InsmodPath = DefaultInsmod
	}
	if out.LipcSetPropPath == "" {
		out.LipcSetPropPath = DefaultLipcSetProp
	}
	if out.LipcGetPropPath == "" {
		out.LipcGetPropPath = DefaultLipcGetProp
	}
	if out.RFKillRoot == "" {
		out.RFKillRoot = DefaultRFKillRoot
	}
	if out.USIDPath == "" {
		out.USIDPath = DefaultUSIDPath
	}
	if out.SettleTime <= 0 {
		out.SettleTime = 500 * time.Millisecond
	}
	if out.SelfPID <= 0 {
		out.SelfPID = os.Getpid()
	}
	if out.Logf == nil {
		out.Logf = func(string, ...any) {}
	}
	if out.RunCmd == nil {
		out.RunCmd = defaultRunCmd
	}
	if out.RunCmdOutput == nil {
		if o.RunCmd != nil {
			runCmd := out.RunCmd
			out.RunCmdOutput = func(ctx context.Context, name string, args ...string) (string, error) {
				return "", runCmd(ctx, name, args...)
			}
		} else {
			out.RunCmdOutput = defaultRunCmdOutput
		}
	}
	if out.SignalProc == nil {
		out.SignalProc = func(pid int, sig syscall.Signal) error {
			return syscall.Kill(pid, sig)
		}
	}
	return out
}

func defaultRunCmdOutput(ctx context.Context, name string, args ...string) (string, error) {
	cmd := exec.CommandContext(ctx, name, args...)
	out, err := cmd.CombinedOutput()
	msg := strings.TrimSpace(string(out))
	if err != nil {
		if msg != "" {
			return msg, fmt.Errorf("%s %v failed: %w (%s)", name, args, err, msg)
		}
		return "", fmt.Errorf("%s %v failed: %w", name, args, err)
	}
	return msg, nil
}

func defaultRunCmd(ctx context.Context, name string, args ...string) error {
	_, err := defaultRunCmdOutput(ctx, name, args...)
	return err
}

// CheckResult summarizes the Kindle PW6 / MediaTek Bluetooth hardware status.
type CheckResult struct {
	ModelName    string       `json:"model_name"`
	Serial       string       `json:"serial,omitempty"`
	DevicePath   string       `json:"device_path"`
	DeviceExists bool         `json:"device_exists"`
	ModulePath   string       `json:"module_path,omitempty"`
	ModuleLoaded bool         `json:"module_loaded"`
	Holders      []HolderInfo `json:"holders,omitempty"`
	Available    bool         `json:"available"`
}

// Probe inspects the MediaTek Bluetooth device node, kernel module, and holders without modifying state.
func Probe(opts Options) CheckResult {
	o := opts.withDefaults()
	serial := ReadSerial(o.USIDPath)
	model := DetectKindleModel(serial)
	if model == "" {
		model = "Unknown (non-Kindle or pre-2016)"
	}
	res := CheckResult{
		ModelName:  model,
		Serial:     maskSerial(serial),
		DevicePath: o.DevicePath,
	}
	if _, err := os.Stat(o.DevicePath); err == nil {
		res.DeviceExists = true
	}
	modPath := FindBTModule(o)
	if modPath != "" {
		res.ModulePath = modPath
		res.ModuleLoaded = IsModuleLoaded(o.ProcRoot, modPath)
	}
	res.Holders = FindHolders(o.ProcRoot, o.DevicePath, o.SelfPID)
	res.Available = res.DeviceExists && len(res.Holders) == 0
	return res
}

func maskSerial(s string) string {
	if len(s) <= 8 {
		return s
	}
	return s[:6] + strings.Repeat("*", len(s)-8) + s[len(s)-2:]
}

// Prepare ensures the MediaTek BT kernel module is loaded and /dev/stpbt is free of conflicting holders.
// It never touches critical Wi-Fi/CONSYS processes.
func Prepare(ctx context.Context, opts Options) error {
	o := opts.withDefaults()

	if modPath := FindBTModule(o); modPath != "" {
		if IsModuleLoaded(o.ProcRoot, modPath) {
			o.Logf("BT kernel module already loaded: %s", filepath.Base(modPath))
		} else {
			o.Logf("Loading BT kernel module: %s", modPath)
			cmdCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
			err := o.RunCmd(cmdCtx, o.InsmodPath, modPath)
			cancel()
			if err != nil {
				o.Logf("insmod %s failed (continuing check): %v", modPath, err)
			} else {
				time.Sleep(o.SettleTime)
			}
		}
	}

	if _, err := os.Stat(o.DevicePath); err != nil {
		return fmt.Errorf("%s does not exist: %w", o.DevicePath, err)
	}

	holders := FindHolders(o.ProcRoot, o.DevicePath, o.SelfPID)
	if len(holders) == 0 {
		if o.DisableStockBTUI {
			if st, ok := readLipcBTState(ctx, o); ok && !isBTStateOff(st) {
				o.Logf("[BT] Kindle native BTstate=%q while %s idle; syncing native switch OFF...", st, o.DevicePath)
				syncLipcBTOff(ctx, o)
			}
		}
		o.Logf("%s is available", o.DevicePath)
		return nil
	}

	// When KRemote is configured to turn off Kindle BT on exit (default power-saving mode),
	// ask live com.lab126.btfd to flip BTenable=0:1 BEFORE stopping btmanagerd so Kindle's own
	// status bar & persistent Bluetooth switch genuinely transition to OFF!
	if o.DisableStockBTUI && hasStockBTHolder(holders) {
		o.Logf("[BT] Syncing Kindle native Bluetooth switch OFF before releasing %s...", o.DevicePath)
		syncLipcBTOff(ctx, o)
		holders = FindHolders(o.ProcRoot, o.DevicePath, o.SelfPID)
		if len(holders) == 0 {
			o.Logf("%s is now available after native BT off", o.DevicePath)
			return nil
		}
	}

	o.Logf("%s is busy (%d holder(s)), evicting stock BT holders safely...", o.DevicePath, len(holders))
	if err := evictHolders(ctx, o, holders); err != nil {
		return err
	}

	if remaining := FindHolders(o.ProcRoot, o.DevicePath, o.SelfPID); len(remaining) == 0 {
		o.Logf("%s is now available", o.DevicePath)
		return nil
	}

	// Give initctl / kernel driver extra time to release the fd.
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-time.After(minDuration(2*time.Second, o.SettleTime*4)):
	}

	if remaining := FindHolders(o.ProcRoot, o.DevicePath, o.SelfPID); len(remaining) > 0 {
		return fmt.Errorf("%s still held after cleanup: %s", o.DevicePath, remaining[0].String())
	}
	o.Logf("%s is now available", o.DevicePath)
	return nil
}

func minDuration(a, b time.Duration) time.Duration {
	if a < b {
		return a
	}
	return b
}

func evictHolders(ctx context.Context, o Options, holders []HolderInfo) error {
	for _, h := range holders {
		o.Logf("%s held by %s", o.DevicePath, h.String())
		if CriticalComms[h.Comm] {
			return fmt.Errorf("refusing to evict critical Wi-Fi/CONSYS process %s", h.String())
		}
	}

	stockJobs := map[string]bool{}
	for _, h := range holders {
		if StockBTJobs[h.Comm] {
			stockJobs[h.Comm] = true
		}
	}
	if stockJobs["acsbtfd"] {
		stockJobs["btmanagerd"] = true
	}

	// Stop btmanagerd before acsbtfd to minimize upstart respawn races.
	for _, job := range []string{"btmanagerd", "acsbtfd", "bluetoothd"} {
		if !stockJobs[job] {
			continue
		}
		o.Logf("Stopping stock BT upstart service %q", job)
		cmdCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
		if err := o.RunCmd(cmdCtx, o.InitctlPath, "stop", job); err != nil {
			o.Logf("initctl stop %s warning: %v", job, err)
		}
		cancel()
	}
	if len(stockJobs) > 0 {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(o.SettleTime):
		}
	}

	// Re-scan remaining holders (including any stock BT process on 5.17 whose upstart job name differed).
	remaining := FindHolders(o.ProcRoot, o.DevicePath, o.SelfPID)
	for _, h := range remaining {
		if CriticalComms[h.Comm] {
			return fmt.Errorf("refusing to evict critical Wi-Fi/CONSYS process %s", h.String())
		}
		if len(FindHolders(o.ProcRoot, o.DevicePath, o.SelfPID)) == 0 {
			return nil
		}
		for _, sig := range []syscall.Signal{syscall.SIGTERM, syscall.SIGKILL} {
			if len(FindHolders(o.ProcRoot, o.DevicePath, o.SelfPID)) == 0 {
				break
			}
			o.Logf("Sending %s to holder %s", sig, h.String())
			if err := o.SignalProc(h.PID, sig); err != nil {
				o.Logf("Signal pid=%d warning: %v", h.PID, err)
				break
			}
			select {
			case <-ctx.Done():
				return ctx.Err()
			case <-time.After(o.SettleTime):
			}
		}
	}
	return nil
}

func hasStockBTHolder(holders []HolderInfo) bool {
	for _, h := range holders {
		if StockBTJobs[h.Comm] {
			return true
		}
	}
	return false
}

func isBTStateOff(state string) bool {
	s := strings.ToLower(strings.TrimSpace(state))
	switch s {
	case "", "0", "off", "false", "disabled", "disable", "down", "none", "idle", "0:0", "0:1":
		return true
	}
	return strings.Contains(s, "off") || strings.Contains(s, "disabled")
}

func readLipcBTState(ctx context.Context, o Options) (string, bool) {
	if o.LipcGetPropPath == "" {
		return "", false
	}
	if _, err := os.Stat(o.LipcGetPropPath); err != nil {
		return "", false
	}
	for _, flag := range []string{"-s", "-i"} {
		cmdCtx, cancel := context.WithTimeout(ctx, 1500*time.Millisecond)
		out, err := o.RunCmdOutput(cmdCtx, o.LipcGetPropPath, flag, "com.lab126.btfd", "BTstate")
		cancel()
		if err == nil {
			return strings.TrimSpace(out), true
		}
	}
	return "", false
}

// syncLipcBTOff asks Amazon's live com.lab126.btfd framework daemon to switch Bluetooth OFF
// and waits briefly for BTstate / /dev/stpbt to settle so Kindle's persistent UI toggle flips OFF.
func syncLipcBTOff(ctx context.Context, o Options) bool {
	if o.LipcSetPropPath == "" {
		return false
	}
	if _, err := os.Stat(o.LipcSetPropPath); err != nil {
		return false
	}
	if before, ok := readLipcBTState(ctx, o); ok {
		o.Logf("[BT] Kindle LIPC BTstate before off: %q", before)
	}

	sentOK := false
	cmdCtx, cancel := context.WithTimeout(ctx, 2*time.Second)
	if err := o.RunCmd(cmdCtx, o.LipcSetPropPath, "-s", "com.lab126.btfd", "BTenable", "0:1"); err != nil {
		o.Logf("[BT] lipc BTenable 0:1 note: %v", err)
	} else {
		sentOK = true
		o.Logf("[BT] lipc com.lab126.btfd BTenable 0:1 sent")
	}
	cancel()

	// Best-effort disable BLE side-flag if exposed on this firmware.
	bleCtx, bleCancel := context.WithTimeout(ctx, 1200*time.Millisecond)
	_ = o.RunCmd(bleCtx, o.LipcSetPropPath, "-s", "com.lab126.btfd", "BLEenable", "0:1")
	bleCancel()

	if !sentOK {
		return false
	}

	// Give btfd/btmanagerd time to persist BTstate=OFF and update Kindle's system status bar
	// BEFORE any subsequent initctl stop btmanagerd aborts it mid-transition.
	step := minDuration(150*time.Millisecond, o.SettleTime)
	if step <= 0 {
		step = 50 * time.Millisecond
	}
	maxWait := minDuration(900*time.Millisecond, o.SettleTime*3)
	deadline := time.Now().Add(maxWait)
	for {
		if after, ok := readLipcBTState(ctx, o); ok && isBTStateOff(after) {
			o.Logf("[BT] Kindle LIPC BTstate confirmed OFF (%q)", after)
			return true
		}
		if time.Now().After(deadline) {
			break
		}
		select {
		case <-ctx.Done():
			return sentOK
		case <-time.After(step):
		}
	}
	if after, ok := readLipcBTState(ctx, o); ok {
		o.Logf("[BT] Kindle LIPC BTstate after wait: %q", after)
	}
	return sentOK
}

// setBluetoothRFKill toggles ONLY rfkill entries whose type file is strictly "bluetooth".
// Wi-Fi ("wlan") and all other rfkill types are NEVER touched.
func setBluetoothRFKill(o Options, enable bool) int {
	if o.RFKillRoot == "" {
		return 0
	}
	entries, err := os.ReadDir(o.RFKillRoot)
	if err != nil {
		return 0
	}
	val := []byte("0\n")
	if enable {
		val = []byte("1\n")
	}
	changed := 0
	for _, entry := range entries {
		name := entry.Name()
		if !strings.HasPrefix(name, "rfkill") {
			continue
		}
		typePath := filepath.Join(o.RFKillRoot, name, "type")
		rawType, err := os.ReadFile(typePath)
		if err != nil {
			continue
		}
		if strings.ToLower(strings.TrimSpace(string(rawType))) != "bluetooth" {
			continue
		}
		statePath := filepath.Join(o.RFKillRoot, name, "state")
		if err := os.WriteFile(statePath, val, 0o644); err != nil {
			o.Logf("[BT] rfkill %s write note: %v", name, err)
			continue
		}
		changed++
		o.Logf("[BT] rfkill %s (bluetooth) set state=%s", name, strings.TrimSpace(string(val)))
	}
	return changed
}

// PreOpen unblocks bluetooth-only rfkill and powers on the MediaTek Bluetooth subsystem via wmt_cli if present.
func PreOpen(ctx context.Context, opts Options) error {
	o := opts.withDefaults()
	setBluetoothRFKill(o, true)
	if _, err := os.Stat(o.WmtCLIPath); err != nil {
		return nil
	}
	cmdCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	err := o.RunCmd(cmdCtx, o.WmtCLIPath, "bluetooth", "on")
	cancel()
	if err != nil {
		if errors.Is(err, context.DeadlineExceeded) || errors.Is(cmdCtx.Err(), context.DeadlineExceeded) {
			return fmt.Errorf("wmt_service timed out bringing Bluetooth up: %w", err)
		}
		o.Logf("wmt_cli bluetooth on exited with warning (continuing): %v", err)
	} else {
		// Brief settle after waking BT sub-core (especially right after a prior PowerOffBT).
		settle := minDuration(200*time.Millisecond, o.SettleTime)
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(settle):
		}
	}
	return nil
}

// PowerOffBT cleanly disables Kindle's Bluetooth radio without affecting Wi-Fi/CONSYS.
// Order:
//  1. Sync Amazon's native LIPC Bluetooth switch to OFF & wait briefly for btfd to persist UI state.
//  2. Safely evict any stock BT process (btmanagerd/acsbtfd) still holding /dev/stpbt.
//  3. Ask MediaTek wmt_cli (if present) to power off only the BT sub-function (Wi-Fi untouched).
//  4. Soft-block strictly bluetooth-only rfkill nodes (never wlan).
func PowerOffBT(ctx context.Context, opts Options) error {
	o := opts.withDefaults()

	// 1. Sync Kindle OS UI/btfd Bluetooth state to OFF BEFORE stopping stock daemons.
	lipcOK := syncLipcBTOff(ctx, o)

	// 2. Ensure no stock BT daemon keeps /dev/stpbt open (closing the last fd lets wmt_cdev_bt power down BT).
	if holders := FindHolders(o.ProcRoot, o.DevicePath, o.SelfPID); len(holders) > 0 {
		o.Logf("[BT] Releasing %d stock BT holder(s) on %s for power-off...", len(holders), o.DevicePath)
		if err := evictHolders(ctx, o, holders); err != nil {
			return err
		}
	}

	// 3. Explicitly power down MediaTek BT sub-core if wmt_cli is present (never touches Wi-Fi).
	wmtDone := false
	if o.WmtCLIPath != "" {
		if _, err := os.Stat(o.WmtCLIPath); err == nil {
			cmdCtx, cancel := context.WithTimeout(ctx, 4*time.Second)
			if err := o.RunCmd(cmdCtx, o.WmtCLIPath, "bluetooth", "off"); err != nil {
				o.Logf("[BT] wmt_cli bluetooth off note: %v", err)
			} else {
				wmtDone = true
			}
			cancel()
		}
	}

	// 4. Soft-block strictly bluetooth-only rfkill nodes (never touches wlan).
	rfCount := setBluetoothRFKill(o, false)

	o.Logf("[BT] Bluetooth radio powered off (lipc=%v wmt=%v rfkill=%d, Wi-Fi untouched)", lipcOK, wmtDone, rfCount)
	return nil
}

// RestoreStockBT best-effort restarts Amazon's btmanagerd when KRemote shuts down.
func RestoreStockBT(ctx context.Context, opts Options) {
	o := opts.withDefaults()
	if _, err := os.Stat(o.InitctlPath); err != nil {
		return
	}
	cmdCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	if err := o.RunCmd(cmdCtx, o.InitctlPath, "start", "btmanagerd"); err != nil {
		o.Logf("initctl start btmanagerd note: %v", err)
	}
}

// FindBTModule searches /lib/modules/<release>/extra for MediaTek/BT kernel modules.
func FindBTModule(opts Options) string {
	o := opts.withDefaults()
	base := o.ModulesBaseDir
	if base == "" {
		rel := o.KernelRelease
		if rel == "" {
			rel = kernelRelease()
		}
		if rel == "" {
			return ""
		}
		base = filepath.Join("/lib/modules", rel, "extra")
	}

	for _, pattern := range DefaultModulePatterns {
		matches, _ := filepath.Glob(filepath.Join(base, pattern))
		if len(matches) > 0 {
			return matches[0]
		}
		var found string
		_ = filepath.WalkDir(base, func(path string, d os.DirEntry, err error) error {
			if err != nil || d.IsDir() {
				return nil
			}
			if ok, _ := filepath.Match(pattern, d.Name()); ok {
				found = path
				return filepath.SkipAll
			}
			return nil
		})
		if found != "" {
			return found
		}
	}
	return ""
}

// IsModuleLoaded checks /proc/modules to see if the module is already loaded.
func IsModuleLoaded(procRoot, modulePath string) bool {
	if procRoot == "" {
		procRoot = "/proc"
	}
	modName := strings.TrimSuffix(filepath.Base(modulePath), ".ko")
	data, err := os.ReadFile(filepath.Join(procRoot, "modules"))
	if err != nil {
		return false
	}
	for _, line := range strings.Split(string(data), "\n") {
		fields := strings.Fields(line)
		if len(fields) > 0 && fields[0] == modName {
			return true
		}
	}
	return false
}

// FindHolders scans /proc/<pid>/fd for processes holding devicePath (excluding selfPID).
func FindHolders(procRoot, devicePath string, selfPID int) []HolderInfo {
	if procRoot == "" {
		procRoot = "/proc"
	}
	entries, err := os.ReadDir(procRoot)
	if err != nil {
		return nil
	}
	var holders []HolderInfo
	for _, entry := range entries {
		if !entry.IsDir() {
			continue
		}
		pid, err := strconv.Atoi(entry.Name())
		if err != nil || pid <= 0 || pid == selfPID {
			continue
		}
		fdDir := filepath.Join(procRoot, entry.Name(), "fd")
		fds, err := os.ReadDir(fdDir)
		if err != nil {
			continue
		}
		matched := false
		for _, fd := range fds {
			target, err := os.Readlink(filepath.Join(fdDir, fd.Name()))
			if err == nil && target == devicePath {
				matched = true
				break
			}
		}
		if matched {
			holders = append(holders, readHolderInfo(procRoot, pid))
		}
	}
	return holders
}

func readHolderInfo(procRoot string, pid int) HolderInfo {
	pidDir := filepath.Join(procRoot, strconv.Itoa(pid))
	commBytes, _ := os.ReadFile(filepath.Join(pidDir, "comm"))
	cmdBytes, _ := os.ReadFile(filepath.Join(pidDir, "cmdline"))
	exe, _ := os.Readlink(filepath.Join(pidDir, "exe"))
	uid := -1
	if fi, err := os.Stat(pidDir); err == nil {
		if st, ok := fi.Sys().(*syscall.Stat_t); ok {
			uid = int(st.Uid)
		}
	}
	cmd := strings.TrimSpace(string(bytes.ReplaceAll(cmdBytes, []byte{0}, []byte{' '})))
	return HolderInfo{
		PID:     pid,
		Comm:    strings.TrimSpace(string(commBytes)),
		Cmdline: cmd,
		Exe:     exe,
		UID:     uid,
	}
}

// ReadSerial reads the Kindle serial number from /proc/usid.
func ReadSerial(usidPath string) string {
	if usidPath == "" {
		usidPath = DefaultUSIDPath
	}
	data, err := os.ReadFile(usidPath)
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(data))
}

const b32Chars = "0123456789ABCDEFGHJKLMNPQRSTUVWX"

var b32Lookup = func() map[byte]int {
	m := make(map[byte]int, len(b32Chars))
	for i := 0; i < len(b32Chars); i++ {
		m[b32Chars[i]] = i
	}
	return m
}()

var kindleModelCodes = map[int]string{
	// MediaTek CONSYS platforms (11th gen+)
	0x690: "Kindle PW5", 0x700: "Kindle PW5", 0x6FF: "Kindle PW5", 0x7AD: "Kindle PW5",
	0x829: "Kindle PW5", 0x82A: "Kindle PW5", 0x971: "Kindle PW5", 0x972: "Kindle PW5", 0x9B3: "Kindle PW5",
	0x84D: "Kindle Basic 4", 0x8BB: "Kindle Basic 4", 0x86A: "Kindle Basic 4",
	0x958: "Kindle Basic 4", 0x957: "Kindle Basic 4", 0x7F1: "Kindle Basic 4", 0x84C: "Kindle Basic 4",
	0x8F2: "Kindle Scribe", 0x974: "Kindle Scribe", 0x8C3: "Kindle Scribe", 0x847: "Kindle Scribe",
	0x975: "Kindle Scribe", 0x874: "Kindle Scribe", 0x875: "Kindle Scribe", 0x8E0: "Kindle Scribe",
	0xE85: "Kindle Basic 5", 0xE86: "Kindle Basic 5", 0xE84: "Kindle Basic 5",
	0xE83: "Kindle Basic 5", 0x2909: "Kindle Basic 5", 0xE82: "Kindle Basic 5", 0xE75: "Kindle Basic 5",
	0xC89: "Kindle PW6", 0xC86: "Kindle PW6", 0xC7F: "Kindle PW6", 0xC7E: "Kindle PW6",
	0xE2A: "Kindle PW6", 0xE25: "Kindle PW6", 0xE23: "Kindle PW6", 0xE28: "Kindle PW6",
	0xE45: "Kindle PW6", 0xE5A: "Kindle PW6",
	0xFA0: "Kindle Scribe 2", 0xFA1: "Kindle Scribe 2", 0xFE5: "Kindle Scribe 2", 0xF9D: "Kindle Scribe 2",
	0xFE4: "Kindle Scribe 2", 0xFE3: "Kindle Scribe 2", 0x102E: "Kindle Scribe 2", 0x102D: "Kindle Scribe 2",
	0xE29: "Kindle Colorsoft", 0xE24: "Kindle Colorsoft", 0xE2B: "Kindle Colorsoft", 0xE26: "Kindle Colorsoft",
	0xE22: "Kindle Colorsoft", 0xC9F: "Kindle Colorsoft", 0xE27: "Kindle Colorsoft", 0xE5B: "Kindle Colorsoft",
	0xE46: "Kindle Colorsoft", 0x10A6: "Kindle Colorsoft", 0x10A5: "Kindle Colorsoft", 0x11D7: "Kindle Colorsoft",
	0x12F0: "Kindle Scribe 3", 0x12EE: "Kindle Scribe 3", 0x12F4: "Kindle Scribe 3",
	0x11E8: "Kindle Scribe 3", 0x11EA: "Kindle Scribe 3", 0x10A4: "Kindle Scribe 3",
	0x13BF: "Kindle Scribe CS", 0x12EF: "Kindle Scribe CS", 0x12F1: "Kindle Scribe CS",
	0x11E9: "Kindle Scribe CS", 0x11EB: "Kindle Scribe CS", 0x10D7: "Kindle Scribe CS",
}

// DetectKindleModel identifies the MediaTek Kindle model from its serial number.
func DetectKindleModel(serial string) string {
	if len(serial) < 6 {
		return ""
	}
	s := strings.ToUpper(strings.TrimSpace(serial))
	var code int
	if s[0] == 'G' {
		v0, ok0 := b32Lookup[s[3]]
		v1, ok1 := b32Lookup[s[4]]
		v2, ok2 := b32Lookup[s[5]]
		if !ok0 || !ok1 || !ok2 {
			return ""
		}
		code = (v0 << 10) | (v1 << 5) | v2
	} else {
		parsed, err := strconv.ParseInt(s[2:4], 16, 32)
		if err != nil {
			return ""
		}
		code = int(parsed)
	}
	if name, ok := kindleModelCodes[code]; ok {
		return fmt.Sprintf("%s (0x%X)", name, code)
	}
	return fmt.Sprintf("Kindle (0x%X)", code)
}

// OpenTransport prepares /dev/stpbt, powers on BT via wmt_cli, and opens a close-interruptible H4 transport.
// Retries automatically if wmt_cli bluetooth on triggers a transient EBUSY or stock BT respawn on 5.17+.
func OpenTransport(ctx context.Context, opts Options) (io.ReadWriteCloser, error) {
	o := opts.withDefaults()
	var lastErr error
	for attempt := 0; attempt < 3; attempt++ {
		if attempt > 0 {
			o.Logf("Retrying %s open (%d/3) after: %v", o.DevicePath, attempt+1, lastErr)
			select {
			case <-ctx.Done():
				return nil, ctx.Err()
			case <-time.After(o.SettleTime):
			}
		}
		if err := Prepare(ctx, o); err != nil {
			lastErr = err
			if strings.Contains(err.Error(), "critical Wi-Fi") {
				return nil, err
			}
			continue
		}
		if err := PreOpen(ctx, o); err != nil {
			return nil, err
		}
		tr, err := openDevice(o.DevicePath)
		if err == nil {
			return tr, nil
		}
		lastErr = err
	}
	return nil, lastErr
}
