package daemon

import (
	"bytes"
	"context"
	"encoding/hex"
	"errors"
	"fmt"
	"maps"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"kremote/internal/asr"
	"kremote/internal/ble"
	"kremote/internal/g9n9n"
	"kremote/internal/llm"
	"kremote/internal/mtk"
)

// ScanCandidate describes a discovered BLE peripheral.
type ScanCandidate struct {
	Address  string `json:"address"`
	AddrType uint8  `json:"addr_type"`
	Name     string `json:"name"`
	RSSI     int8   `json:"rssi"`
	IsG9N9N  bool   `json:"is_g9n9n"`
	HasHID   bool   `json:"has_hid"`
	HasATVV  bool   `json:"has_atvv"`
}

// RuntimeStatus is returned by GET /status.
type RuntimeStatus struct {
	Version            string                  `json:"version"`
	BTReady            bool                    `json:"bt_ready"`
	Suspended          bool                    `json:"suspended,omitempty"`
	LocalBTAddr        string                  `json:"local_bt_addr,omitempty"`
	Connected          bool                    `json:"connected"`
	DeviceAddress      string                  `json:"device_address,omitempty"`
	DeviceName         string                  `json:"device_name,omitempty"`
	DeviceManufacturer string                  `json:"device_manufacturer,omitempty"`
	DeviceModel        string                  `json:"device_model,omitempty"`
	FirmwareRev        string                  `json:"firmware_rev,omitempty"`
	SoftwareRev        string                  `json:"software_rev,omitempty"`
	HardwareRev        string                  `json:"hardware_rev,omitempty"`
	PnPID              string                  `json:"pnp_id,omitempty"`
	HIDVersion         string                  `json:"hid_version,omitempty"`
	RemoteTier         g9n9n.RemoteTier        `json:"remote_tier,omitempty"`
	RemoteBadge        string                  `json:"remote_badge,omitempty"`
	RemoteSummary      string                  `json:"remote_summary,omitempty"`
	HandsFreeSupported bool                    `json:"hands_free_supported"`
	BatteryLevel       int                     `json:"battery_level"`
	VoiceReady         bool                    `json:"voice_ready"`
	VoiceState         string                  `json:"voice_state"`
	ATVV               *g9n9n.ATVVCapabilities `json:"atvv,omitempty"`
	LastTranscript     string                  `json:"last_transcript,omitempty"`
	LastASRMs          int64                   `json:"last_asr_ms,omitempty"`
	LastError          string                  `json:"last_error,omitempty"`
	BusyTask           string                  `json:"busy_task,omitempty"`
	TaskSeq            uint64                  `json:"task_seq"`
	TaskMessage        string                  `json:"task_message,omitempty"`
	TaskOK             *bool                   `json:"task_ok,omitempty"`
	ScanResults        []ScanCandidate         `json:"scan_results"`
	PairedDevices      PairedDeviceList        `json:"paired_devices"`
	ASRPreset          string                  `json:"asr_preset"`
	ASRModel           string                  `json:"asr_model"`
}

type ringLogger struct {
	mu           sync.Mutex
	lines        []string
	max          int
	logFile      string
	file         *os.File
	writtenBytes int64
	mirrorPath   string
	mirrorFile   *os.File
	mirrorBytes  int64
}

func newRingLogger(logFile, mirrorPath string) *ringLogger {
	if mirrorPath == logFile {
		mirrorPath = ""
	}
	return &ringLogger{max: 250, logFile: logFile, mirrorPath: mirrorPath}
}

func resolveLogPaths(dataDir string) (primary, mirror string) {
	cleanData := filepath.Clean(dataDir)
	tmpDir := filepath.Clean(os.TempDir())
	if cleanData == "/tmp" || strings.HasPrefix(cleanData, "/tmp/") || strings.HasPrefix(cleanData, tmpDir+string(os.PathSeparator)) {
		return filepath.Join(dataDir, "kremote.log"), ""
	}
	return "/tmp/kremote_run/kremote.log", filepath.Join(dataDir, "kremote.log")
}

func (l *ringLogger) Logf(format string, args ...any) {
	msg := fmt.Sprintf("%s %s", time.Now().Format("15:04:05"), fmt.Sprintf(format, args...))
	l.mu.Lock()
	l.lines = append(l.lines, msg)
	if len(l.lines) > l.max {
		l.lines = l.lines[len(l.lines)-l.max:]
	}
	if l.logFile != "" {
		l.appendTargetLocked(&l.file, &l.writtenBytes, l.logFile, 65536, msg+"\n")
	}
	if l.mirrorPath != "" {
		// On Kindle VFAT (/mnt/us), open -> write -> close immediately so directory entry & size survive hard resets.
		l.appendSyncCloseLocked(&l.mirrorBytes, l.mirrorPath, 32768, msg+"\n")
	}
	l.mu.Unlock()
}

func (l *ringLogger) appendSyncCloseLocked(written *int64, path string, maxBytes int64, line string) {
	if *written == 0 {
		_ = os.MkdirAll(filepath.Dir(path), 0o755)
		if fi, err := os.Stat(path); err == nil {
			*written = fi.Size()
		}
	}
	if *written > maxBytes {
		keep := maxBytes / 2
		if data, err := os.ReadFile(path); err == nil && int64(len(data)) > keep {
			_ = os.WriteFile(path, data[int64(len(data))-keep:], 0o644)
			*written = keep
		} else {
			_ = os.WriteFile(path, nil, 0o644)
			*written = 0
		}
	}
	f, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
	if err != nil {
		return
	}
	n, _ := f.WriteString(line)
	_ = f.Close()
	*written += int64(n)
}

func (l *ringLogger) appendTargetLocked(fp **os.File, written *int64, path string, maxBytes int64, line string) {
	if *fp == nil {
		_ = os.MkdirAll(filepath.Dir(path), 0o755)
		if fi, err := os.Stat(path); err == nil {
			*written = fi.Size()
		}
		f, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
		if err != nil {
			return
		}
		*fp = f
	}
	if *written > maxBytes {
		_ = (*fp).Close()
		*fp = nil
		keep := maxBytes / 2
		if data, err := os.ReadFile(path); err == nil && int64(len(data)) > keep {
			_ = os.WriteFile(path, data[int64(len(data))-keep:], 0o644)
			*written = keep
		} else {
			*written = 0
		}
		f, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
		if err != nil {
			return
		}
		*fp = f
	}
	n, _ := (*fp).WriteString(line)
	*written += int64(n)
}

func (l *ringLogger) Close() {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.file != nil {
		_ = l.file.Close()
		l.file = nil
	}
	if l.mirrorFile != nil {
		_ = l.mirrorFile.Close()
		l.mirrorFile = nil
	}
	// Atomically replace mirrorPath via temp rename on clean shutdown so Kindle MTP / MacDroid
	// refreshes its cached MTP object metadata & file size immediately.
	// Trim by line count (last 220 lines, capped at 32KB) rather than exact 32768 bytes so the
	// file size changes across runs and MTP/FileProvider clients never serve stale cached copies.
	if l.mirrorPath != "" && l.logFile != "" {
		if data, err := os.ReadFile(l.logFile); err == nil && len(data) > 0 {
			lines := strings.Split(strings.TrimRight(string(data), "\n"), "\n")
			if len(lines) > 220 {
				lines = lines[len(lines)-220:]
			}
			out := []byte(strings.Join(lines, "\n") + "\n")
			if len(out) > 32768 {
				out = out[len(out)-32768:]
				if idx := bytes.IndexByte(out, '\n'); idx >= 0 && idx+1 < len(out) {
					out = out[idx+1:]
				}
			}
			tmp := l.mirrorPath + ".tmp"
			if err := os.WriteFile(tmp, out, 0o644); err == nil {
				_ = os.Rename(tmp, l.mirrorPath)
			}
		}
	}
}

func (l *ringLogger) Lines() []string {
	l.mu.Lock()
	defer l.mu.Unlock()
	out := make([]string, len(l.lines))
	copy(out, l.lines)
	return out
}

// Daemon coordinates MTK BLE transport, G9N9N HID + ATVV sessions, ASR transcription, and KOReader delivery.
type Daemon struct {
	Version    string
	ConfigPath string

	OpenTransport func(ctx context.Context, devicePath string, logf func(string, ...any)) (ble.Transport, error)
	SleepClock    func() time.Duration
	ASRClient     *asr.Client
	LLMClient     *llm.Client

	aiMu     sync.Mutex
	aiCancel context.CancelFunc
	aiSeq    uint64
	aiStatus AIStatusSnapshot

	cfgMu      sync.RWMutex
	cfg        Config
	logger     *ringLogger
	ko         *KOReaderClient
	keyStore   *ble.KeyStore
	gattCache  *ble.GATTCache
	gestures   *g9n9n.GestureRecognizer
	hci        *ble.HCI
	httpServer *http.Server
	listenAddr string

	stateMu        sync.Mutex
	connectMu      sync.Mutex
	connCancel     context.CancelFunc
	btReady        bool
	activeLink     *ble.Link
	activeGATT     *ble.GATTClient
	activeATVV     *g9n9n.ATVVSession
	activeParser   *g9n9n.HIDParser
	activeName     string
	activeAddr     string
	activeMfg      string
	activeModel    string
	activeFW       string
	activeSW       string
	activeHW       string
	activePnPID    string
	activeHIDVer   string
	activeProfile  g9n9n.RemoteHardwareProfile
	batteryLevel   int
	voiceReady     bool
	voiceState     string
	lastTranscript string
	lastASRMs      int64
	lastError      string
	busyTask       string
	taskSeq        uint64
	taskMessage    string
	taskOK         *bool
	scanResults    []ScanCandidate
	manualHold       bool
	suspended        bool
	powerSeq         uint64
	hciSleepBase     time.Duration
	needsHCIRecovery bool
	lastResumeAt     time.Time
	autoCancel       context.CancelFunc
	scanning       bool
	reconnStarted  bool
	stopReconnCh   chan struct{}
	reconnWakeCh   chan struct{}
	koQueue        chan func()
	closeOnce      sync.Once
}

func NewDaemon(version, configPath string, cfg Config) *Daemon {
	if version == "" {
		version = "v1.0.9"
	}
	cfg = cfg.WithDefaults(filepath.Dir(configPath))
	logPath, mirrorPath := resolveLogPaths(cfg.DataDir)
	d := &Daemon{
		Version:      version,
		ConfigPath:   configPath,
		SleepClock:   defaultSystemSleepDuration,
		ASRClient:    asr.NewClient(),
		LLMClient:    llm.NewClient(),
		aiStatus:     AIStatusSnapshot{State: "idle"},
		cfg:          cfg,
		logger:       newRingLogger(logPath, mirrorPath),
		ko:           NewKOReaderClient(cfg.KOReaderAddr),
		keyStore:     ble.NewKeyStore(filepath.Join(cfg.DataDir, "pairing_keys.json")),
		gattCache:    ble.NewGATTCache(filepath.Join(cfg.DataDir, "gatt_cache.json")),
		batteryLevel: -1,
		voiceState:   "idle",
		stopReconnCh: make(chan struct{}),
		reconnWakeCh: make(chan struct{}, 1),
		koQueue:      make(chan func(), 32),
	}
	d.ASRClient.Logf = d.logger.Logf
	d.OpenTransport = func(ctx context.Context, devPath string, logf func(string, ...any)) (ble.Transport, error) {
		curCfg := d.GetConfig()
		return mtk.OpenTransport(ctx, mtk.Options{
			DevicePath:       devPath,
			DisableStockBTUI: !curCfg.RestoreStockBTOnExit,
			Logf:             logf,
		})
	}
	d.gestures = g9n9n.NewGestureRecognizer(d.hasBinding, func(btn g9n9n.Button, g g9n9n.Gesture) {
		d.enqueueKO(func() {
			if err := d.TriggerMappedAction(btn, g); err != nil {
				d.logger.Logf("[KOReader] send action error: %v", err)
			}
		})
	})
	d.applyGestureTimings(cfg)
	return d
}

func (d *Daemon) koWorker() {
	for {
		select {
		case <-d.stopReconnCh:
			return
		case fn := <-d.koQueue:
			d.stateMu.Lock()
			asleep := d.suspended
			d.stateMu.Unlock()
			if !asleep && fn != nil {
				fn()
			}
		}
	}
}

func (d *Daemon) enqueueKO(fn func()) {
	if fn == nil {
		return
	}
	select {
	case <-d.stopReconnCh:
		return
	default:
	}
	select {
	case d.koQueue <- fn:
	default:
		d.logger.Logf("[KOReader] delivery queue full, dropping event")
	}
}

func (d *Daemon) applyGestureTimings(cfg Config) {
	d.gestures.LongThreshold = time.Duration(cfg.LongPressMS) * time.Millisecond
	d.gestures.DoubleWindow = time.Duration(cfg.DoubleClickMS) * time.Millisecond
}

func (d *Daemon) hasBinding(btn g9n9n.Button, g g9n9n.Gesture) bool {
	d.cfgMu.RLock()
	defer d.cfgMu.RUnlock()
	key := string(btn) + ":" + string(g)
	act, ok := d.cfg.KeyMap[key]
	return ok && strings.TrimSpace(act) != ""
}

func (d *Daemon) Start(ctx context.Context) error {
	cfg := d.GetConfig()
	ln, err := net.Listen("tcp", cfg.ControlListen)
	if err != nil {
		return fmt.Errorf("listen %s: %w", cfg.ControlListen, err)
	}
	d.listenAddr = ln.Addr().String()
	d.httpServer = &http.Server{
		Handler:           d.buildHTTPHandler(),
		ReadHeaderTimeout: 5 * time.Second,
	}
	go func() {
		if err := d.httpServer.Serve(ln); err != nil && !errors.Is(err, http.ErrServerClosed) {
			d.logger.Logf("[API] server error: %v", err)
		}
	}()
	go d.koWorker()
	d.logger.Logf("[Daemon] KRemote %s listening on http://%s", d.Version, d.listenAddr)

	if err := d.initBluetooth(ctx); err != nil {
		d.setLastError(err.Error())
		d.logger.Logf("[BT] init warning (control API remains up; scheduling background retry): %v", err)
		go d.retryInitBluetooth()
	} else {
		d.startReconnectLoop()
	}
	return nil
}

func (d *Daemon) startReconnectLoop() {
	d.stateMu.Lock()
	if d.reconnStarted || !d.btReady {
		d.stateMu.Unlock()
		return
	}
	d.reconnStarted = true
	d.stateMu.Unlock()
	go d.reconnectLoop()
	d.wakeReconnect()
}

func (d *Daemon) retryInitBluetooth() {
	delays := []time.Duration{800 * time.Millisecond, 1500 * time.Millisecond, 2500 * time.Millisecond}
	for i, delay := range delays {
		select {
		case <-d.stopReconnCh:
			return
		case <-time.After(delay):
		}
		d.stateMu.Lock()
		already := d.btReady
		d.stateMu.Unlock()
		if already {
			d.startReconnectLoop()
			return
		}
		retryCtx, cancel := context.WithTimeout(context.Background(), 6*time.Second)
		err := d.initBluetooth(retryCtx)
		cancel()
		if err == nil {
			d.setLastError("")
			d.logger.Logf("[BT] Background init recovery succeeded on attempt %d", i+1)
			d.startReconnectLoop()
			return
		}
		d.logger.Logf("[BT] Background init retry %d/%d warning: %v", i+1, len(delays), err)
	}
}

func (d *Daemon) ControlAddr() string {
	return d.listenAddr
}

func (d *Daemon) initBluetooth(ctx context.Context) error {
	cfg := d.GetConfig()
	tr, err := d.OpenTransport(ctx, cfg.DevicePath, d.logger.Logf)
	if err != nil {
		return err
	}
	hci := ble.NewHCI(tr, d.logger.Logf)
	if err := hci.Init(ctx); err != nil {
		_ = hci.Close()
		return err
	}
	hci.OnLTKRequest = func(handle uint16, _ [8]byte, _ uint16) {
		link := hci.GetLink(handle)
		c, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		if link != nil {
			if keys, ok := d.keyStore.Get(link.PeerAddr); ok {
				if ltk, err := keys.LTK(); err == nil {
					_ = hci.ReplyLTK(c, handle, ltk)
					return
				}
			}
		}
		_ = hci.ReplyLTKNegative(c, handle)
	}

	d.stateMu.Lock()
	d.hci = hci
	d.btReady = true
	d.hciSleepBase = d.systemSleepDuration()
	d.needsHCIRecovery = false
	d.stateMu.Unlock()
	go d.watchHCI(hci)
	return nil
}

func (d *Daemon) systemSleepDuration() time.Duration {
	if d.SleepClock != nil {
		return d.SleepClock()
	}
	return 0
}

const kernelDeepSleepThreshold = 3 * time.Second

func (d *Daemon) hasKernelSleptLocked() bool {
	if d.hci == nil {
		return false
	}
	cur := d.systemSleepDuration()
	return cur-d.hciSleepBase >= kernelDeepSleepThreshold
}

func (d *Daemon) closeCurrentHCI(hci *ble.HCI) {
	d.stateMu.Lock()
	if d.hci == hci {
		d.hci = nil
		d.btReady = false
		d.needsHCIRecovery = false
	}
	d.stateMu.Unlock()
	if hci != nil {
		_ = hci.Close()
	}
}

func (d *Daemon) watchHCI(hci *ble.HCI) {
	select {
	case <-d.stopReconnCh:
		return
	case <-hci.Closed():
	}
	d.stateMu.Lock()
	wasCurrent := d.hci == hci
	if wasCurrent {
		d.hci = nil
		d.btReady = false
	}
	asleep := d.suspended
	reconnRunning := d.reconnStarted
	d.stateMu.Unlock()
	if wasCurrent {
		d.logger.Logf("[BT] HCI transport closed; scheduling controller recovery")
		if !asleep && reconnRunning {
			d.wakeReconnect()
		}
	}
}

func (d *Daemon) ensureHCI(ctx context.Context) (*ble.HCI, error) {
	d.stateMu.Lock()
	hci := d.hci
	needRecovery := d.needsHCIRecovery
	kernelSlept := d.hasKernelSleptLocked()
	if hci != nil {
		select {
		case <-hci.Closed():
			d.hci = nil
			d.btReady = false
			d.needsHCIRecovery = false
			hci = nil
		default:
		}
	}
	d.stateMu.Unlock()

	if hci != nil && (needRecovery || kernelSlept) {
		if kernelSlept {
			d.logger.Logf("[BT] Kernel sleep detected; reopening Bluetooth controller transport")
			d.closeCurrentHCI(hci)
			hci = nil
		} else {
			probeCtx, cancel := context.WithTimeout(ctx, 1200*time.Millisecond)
			err := hci.Init(probeCtx)
			cancel()
			if err == nil {
				d.stateMu.Lock()
				if d.hci == hci {
					d.needsHCIRecovery = false
					d.hciSleepBase = d.systemSleepDuration()
				}
				d.stateMu.Unlock()
				return hci, nil
			}
			d.logger.Logf("[BT] Post-resume controller reset failed (%v); reopening transport", err)
			d.closeCurrentHCI(hci)
			hci = nil
		}
	}

	if hci != nil {
		return hci, nil
	}
	if err := d.initBluetooth(ctx); err != nil {
		return nil, fmt.Errorf("Bluetooth controller not initialized: %w", err)
	}
	d.startReconnectLoop()
	d.stateMu.Lock()
	hci = d.hci
	d.stateMu.Unlock()
	if hci == nil {
		return nil, errors.New("Bluetooth controller not initialized")
	}
	return hci, nil
}

func (d *Daemon) Stop(ctx context.Context) {
	d.closeOnce.Do(func() {
		close(d.stopReconnCh)
		d.stateMu.Lock()
		d.suspended = true
		d.powerSeq++
		cancel := d.autoCancel
		d.stateMu.Unlock()
		if cancel != nil {
			cancel()
		}
		d.DisconnectActive(ctx, true)
		d.gestures.Reset()

		if d.httpServer != nil {
			_ = d.httpServer.Shutdown(ctx)
		}
		d.stateMu.Lock()
		hci := d.hci
		d.hci = nil
		d.btReady = false
		d.stateMu.Unlock()
		if hci != nil {
			_ = hci.Close()
		}
		cfg := d.GetConfig()
		if cfg.RestoreStockBTOnExit {
			mtk.RestoreStockBT(ctx, mtk.Options{Logf: d.logger.Logf})
		} else {
			if err := mtk.PowerOffBT(ctx, mtk.Options{Logf: d.logger.Logf}); err != nil {
				d.logger.Logf("[BT] power-off warning: %v", err)
			}
		}
		if d.ASRClient != nil {
			d.ASRClient.Close()
		}
		d.logger.Logf("[Daemon] stopped cleanly")
		d.logger.Close()
	})
}

func (d *Daemon) GetConfig() Config {
	d.cfgMu.RLock()
	defer d.cfgMu.RUnlock()
	cp := d.cfg
	cp.Devices = make([]PairedDevice, len(d.cfg.Devices))
	copy(cp.Devices, d.cfg.Devices)
	cp.ASR.Profiles = maps.Clone(d.cfg.ASR.Profiles)
	cp.KeyMap = make(map[string]string, len(d.cfg.KeyMap))
	for k, v := range d.cfg.KeyMap {
		cp.KeyMap[k] = v
	}
	return cp
}

func (d *Daemon) koClient() *KOReaderClient {
	d.cfgMu.RLock()
	ko := d.ko
	d.cfgMu.RUnlock()
	return ko
}

func (d *Daemon) UpdateConfig(next Config) error {
	d.cfgMu.RLock()
	fallbackDir := d.cfg.DataDir
	d.cfgMu.RUnlock()
	if d.ConfigPath != "" {
		cfgDir := filepath.Dir(d.ConfigPath)
		if cfgDir != "" && !isLegacyPluginRuntimeDir(cfgDir) {
			fallbackDir = cfgDir
		}
	}
	next = next.WithDefaults(fallbackDir)
	if err := SaveConfig(d.ConfigPath, next); err != nil {
		return err
	}
	d.cfgMu.Lock()
	d.cfg = next
	if d.ko == nil || d.ko.Addr != next.KOReaderAddr {
		d.ko = NewKOReaderClient(next.KOReaderAddr)
	}
	d.cfgMu.Unlock()

	d.applyGestureTimings(next)
	d.stateMu.Lock()
	if d.activeATVV != nil {
		d.activeATVV.SetMode(next.VoiceMode)
		d.activeATVV.SetGainDB(next.VoiceGainDB)
	}
	d.stateMu.Unlock()
	d.wakeReconnect()
	d.logger.Logf("[Config] updated (preset=%s, voice_mode=%s)", next.ASR.Preset, next.VoiceMode)
	return nil
}

func (d *Daemon) Logs() []string {
	return d.logger.Lines()
}

func (d *Daemon) setLastError(msg string) {
	d.stateMu.Lock()
	d.lastError = msg
	d.stateMu.Unlock()
}

func (d *Daemon) Status() RuntimeStatus {
	cfg := d.GetConfig()
	d.stateMu.Lock()
	autoRecoverSleep := !d.suspended && !d.needsHCIRecovery && d.hasKernelSleptLocked()
	staleAcrossSleep := d.activeLink != nil && (d.needsHCIRecovery || d.hasKernelSleptLocked())

	scanCopy := make([]ScanCandidate, len(d.scanResults))
	copy(scanCopy, d.scanResults)
	var taskOKPtr *bool
	if d.taskOK != nil {
		v := *d.taskOK
		taskOKPtr = &v
	}

	st := RuntimeStatus{
		Version:            d.Version,
		BTReady:            d.btReady,
		Suspended:          d.suspended,
		Connected:          d.activeLink != nil && !staleAcrossSleep,
		DeviceAddress:      d.activeAddr,
		DeviceName:         d.activeName,
		DeviceManufacturer: d.activeMfg,
		DeviceModel:        d.activeModel,
		FirmwareRev:        d.activeFW,
		SoftwareRev:        d.activeSW,
		HardwareRev:        d.activeHW,
		PnPID:              d.activePnPID,
		HIDVersion:         d.activeHIDVer,
		RemoteTier:         d.activeProfile.Tier,
		RemoteBadge:        d.activeProfile.Badge,
		RemoteSummary:      d.activeProfile.Summary,
		HandsFreeSupported: d.activeProfile.HandsFreeSupported,
		BatteryLevel:       d.batteryLevel,
		VoiceReady:         d.voiceReady && !staleAcrossSleep,
		VoiceState:         d.voiceState,
		LastTranscript:     d.lastTranscript,
		LastASRMs:          d.lastASRMs,
		LastError:          d.lastError,
		BusyTask:           d.busyTask,
		TaskSeq:            d.taskSeq,
		TaskMessage:        d.taskMessage,
		TaskOK:             taskOKPtr,
		ScanResults:        scanCopy,
		PairedDevices:      cfg.Devices,
		ASRPreset:          cfg.ASR.Preset,
		ASRModel:           cfg.ASR.Model,
	}
	if d.hci != nil {
		st.LocalBTAddr = d.hci.LocalAddr().String()
	}
	if d.activeATVV != nil && !staleAcrossSleep {
		if caps, ok := d.activeATVV.Capabilities(); ok {
			st.ATVV = &caps
		}
	}
	d.stateMu.Unlock()
	if autoRecoverSleep {
		go d.Resume()
	}
	return st
}

func (d *Daemon) tryBeginAsyncTask(name, startMsg string) (uint64, bool) {
	d.stateMu.Lock()
	defer d.stateMu.Unlock()
	if d.busyTask != "" {
		return d.taskSeq, false
	}
	d.taskSeq++
	d.busyTask = name
	d.taskMessage = startMsg
	d.taskOK = nil
	return d.taskSeq, true
}

func (d *Daemon) finishAsyncTask(seq uint64, ok bool, msg string) {
	d.stateMu.Lock()
	defer d.stateMu.Unlock()
	if d.taskSeq == seq {
		d.busyTask = ""
		d.taskMessage = msg
		d.taskOK = &ok
	}
}

func (d *Daemon) Scan(ctx context.Context, dur time.Duration) ([]ScanCandidate, error) {
	// Cancel any background LE_Create_Connection so HCI_LE_Set_Scan_Parameters never hits 0x0C Command Disallowed.
	d.cancelPendingConnect()
	d.connectMu.Lock()
	defer d.finishManualOperation()

	hci, err := d.ensureHCI(ctx)
	if err != nil {
		return nil, err
	}
	d.stateMu.Lock()
	if d.scanning {
		d.stateMu.Unlock()
		return nil, errors.New("scan already in progress")
	}
	d.scanning = true
	d.stateMu.Unlock()

	defer func() {
		d.stateMu.Lock()
		d.scanning = false
		d.stateMu.Unlock()
	}()

	atvvSvc := ble.MustParseUUID(g9n9n.ATVVServiceUUID)
	var mu sync.Mutex
	found := make(map[string]ScanCandidate)

	scanCtx, cancel := context.WithTimeout(ctx, dur)
	defer cancel()

	err = hci.Scan(scanCtx, func(rep ble.AdvReport) {
		addr := rep.Address.String()
		mu.Lock()
		cand := found[addr]
		cand.Address = addr
		cand.AddrType = rep.AddressType
		cand.RSSI = rep.RSSI
		if rep.Name != "" {
			cand.Name = rep.Name
		}
		for _, u16 := range rep.Service16 {
			if u16 == 0x1812 {
				cand.HasHID = true
			}
		}
		for _, u128 := range rep.Service128 {
			if u128 == atvvSvc {
				cand.HasATVV = true
			}
		}
		cand.IsG9N9N = g9n9n.IsCandidateName(cand.Name) || cand.HasATVV
		found[addr] = cand
		mu.Unlock()
	})
	if err != nil {
		return nil, err
	}

	out := make([]ScanCandidate, 0, len(found))
	for _, c := range found {
		out = append(out, c)
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].IsG9N9N != out[j].IsG9N9N {
			return out[i].IsG9N9N
		}
		if (out[i].Name != "") != (out[j].Name != "") {
			return out[i].Name != ""
		}
		return out[i].RSSI > out[j].RSSI
	})
	d.stateMu.Lock()
	d.scanResults = out
	d.stateMu.Unlock()
	return out, nil
}

// Re-evaluate auto-connect after a manual operation, even when it failed.
func (d *Daemon) finishManualOperation() {
	d.connectMu.Unlock()
	d.wakeReconnect()
}

func (d *Daemon) cancelPendingConnect() {
	d.stateMu.Lock()
	cancel := d.connCancel
	if d.autoCancel != nil {
		cancel = d.autoCancel
	}
	d.stateMu.Unlock()
	if cancel != nil {
		cancel()
	}
}

func (d *Daemon) PairDevice(ctx context.Context, addrStr string, addrType uint8, name string) error {
	addr, err := ble.ParseAddr(addrStr)
	if err != nil {
		return err
	}
	d.cancelPendingConnect()
	d.connectMu.Lock()
	defer d.finishManualOperation()

	pairCtx, pairCancel := context.WithCancel(ctx)
	d.stateMu.Lock()
	d.connCancel = pairCancel
	d.stateMu.Unlock()
	defer func() {
		pairCancel()
		d.stateMu.Lock()
		d.connCancel = nil
		d.stateMu.Unlock()
	}()

	d.disconnectActiveLocked(pairCtx, true)

	d.stateMu.Lock()
	d.manualHold = false
	d.stateMu.Unlock()
	hci, err := d.ensureHCI(pairCtx)
	if err != nil {
		return err
	}

	d.logger.Logf("[BT] Connecting & pairing with %s (%s)...", addr.String(), name)
	link, err := hci.Connect(pairCtx, addr, addrType)
	if err != nil {
		d.setLastError(err.Error())
		return err
	}

	var irk [16]byte
	leLocal := hci.LocalAddr()
	copy(irk[:], leLocal[:])
	smp := ble.NewSMP(link, d.keyStore, irk, d.logger.Logf)
	if err := smp.Pair(pairCtx); err != nil {
		_ = link.Disconnect(context.Background())
		d.setLastError(err.Error())
		return err
	}

	if err := d.setupLinkSession(pairCtx, link, smp, name, true); err != nil {
		_ = link.Disconnect(context.Background())
		d.setLastError(err.Error())
		return err
	}

	d.savePairedDevice(PairedDevice{
		Address:     addr.String(),
		AddrType:    addrType,
		Name:        d.activeNameOr(name),
		AutoConnect: true,
	})
	return nil
}

type connectMode int

const (
	manualConnect connectMode = iota
	fastReconnect
	idleReconnect
)

func (d *Daemon) ConnectDevice(ctx context.Context, addrStr string, addrType uint8) error {
	d.cancelPendingConnect()
	d.connectMu.Lock()
	defer d.finishManualOperation()
	target := PairedDevice{Address: addrStr, AddrType: addrType}
	d.cfgMu.RLock()
	for _, dev := range d.cfg.Devices {
		if addrStr == "" || strings.EqualFold(dev.Address, addrStr) {
			target = dev
			break
		}
	}
	d.cfgMu.RUnlock()
	return d.connectDeviceLocked(ctx, target, manualConnect)
}

func (d *Daemon) connectDeviceLocked(ctx context.Context, target PairedDevice, mode connectMode) error {
	addrStr, addrType, name := target.Address, target.AddrType, target.Name
	if addrStr == "" {
		return errors.New("no paired device configured")
	}

	addr, err := ble.ParseAddr(addrStr)
	if err != nil {
		return err
	}

	connCtx, connCancel := context.WithCancel(ctx)
	d.stateMu.Lock()
	d.connCancel = connCancel
	d.stateMu.Unlock()
	defer func() {
		connCancel()
		d.stateMu.Lock()
		d.connCancel = nil
		d.stateMu.Unlock()
	}()

	d.disconnectActiveLocked(connCtx, false)

	d.stateMu.Lock()
	d.manualHold = false
	d.stateMu.Unlock()
	hci, err := d.ensureHCI(connCtx)
	if err != nil {
		return err
	}

	// Only reserve time for an RPA rotation scan if the peer actually uses a random Resolvable Private Address.
	// Public MAC addresses (addrType == ble.AddrPublic) never rotate even if their MSB falls in 0x40..0x7F.
	mayRotateRPA := addrType != ble.AddrPublic && addr.IsResolvablePrivate()
	if keys, ok := d.keyStore.Get(addr); ok && keys.IRKHex != "" && addrType != ble.AddrPublic {
		mayRotateRPA = true
	}

	connTimeout := 10 * time.Second
	if deadline, ok := connCtx.Deadline(); ok {
		rem := time.Until(deadline)
		if mayRotateRPA && rem > 3*time.Second && rem-3*time.Second < connTimeout {
			connTimeout = rem - 3*time.Second
		} else if rem > 0 && rem < connTimeout {
			connTimeout = rem
		}
	}
	attemptCtx, attemptCancel := context.WithTimeout(connCtx, connTimeout)
	connect := hci.Connect
	if mode == idleReconnect {
		connect = hci.ConnectLowDuty
	}
	link, err := connect(attemptCtx, addr, addrType)
	attemptCancel()
	if err != nil && mayRotateRPA && isRetryableConnectTimeout(err) && connCtx.Err() == nil {
		if altAddr, altType, found := d.findRotatedPeerAddr(connCtx, addr); found {
			d.logger.Logf("[BT] Connect %s timed out, retrying resolved RPA %s", addr.String(), altAddr.String())
			link, err = hci.Connect(connCtx, altAddr, altType)
			if err == nil {
				addr = altAddr
				addrType = altType
			}
		}
	}
	if err != nil {
		if mode == manualConnect || (!errors.Is(err, context.DeadlineExceeded) && !errors.Is(err, context.Canceled)) {
			if errors.Is(err, context.DeadlineExceeded) {
				d.setLastError("未收到遥控器广播，请按遥控器任意键唤醒")
			} else if !errors.Is(err, context.Canceled) {
				d.setLastError(err.Error())
			}
		}
		return err
	}
	var irk [16]byte
	leLocal := hci.LocalAddr()
	copy(irk[:], leLocal[:])
	smp := ble.NewSMP(link, d.keyStore, irk, d.logger.Logf)
	if err := smp.EnsureEncrypted(connCtx); err != nil {
		_ = link.Disconnect(context.Background())
		d.setLastError(err.Error())
		return err
	}
	return d.setupLinkSession(connCtx, link, smp, name, false)
}

func (d *Daemon) activeNameOr(fallback string) string {
	d.stateMu.Lock()
	defer d.stateMu.Unlock()
	if d.activeName != "" {
		return d.activeName
	}
	return fallback
}

func isRetryableConnectTimeout(err error) bool {
	if errors.Is(err, context.DeadlineExceeded) {
		return true
	}
	var hciErr *ble.HCIError
	if errors.As(err, &hciErr) {
		return hciErr.Status == 0x08 || hciErr.Status == 0x10 || hciErr.Status == 0x3E
	}
	return false
}

func (d *Daemon) findRotatedPeerAddr(ctx context.Context, target ble.Addr) (ble.Addr, uint8, bool) {
	d.stateMu.Lock()
	hci := d.hci
	if hci == nil || d.scanning {
		d.stateMu.Unlock()
		return ble.Addr{}, 0, false
	}
	d.scanning = true
	d.stateMu.Unlock()

	defer func() {
		d.stateMu.Lock()
		d.scanning = false
		d.stateMu.Unlock()
	}()

	scanCtx, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()

	var mu sync.Mutex
	var matched ble.Addr
	var matchedType uint8
	found := false

	_ = hci.Scan(scanCtx, func(rep ble.AdvReport) {
		mu.Lock()
		defer mu.Unlock()
		if found {
			return
		}
		// Only match a rotated peer via cryptographic IRK identity resolution.
		// Never fall back to advertising name matching, which would hijack a different
		// remote sharing the same generic name (e.g. "Chromecast Remote").
		if rep.AddressType != ble.AddrPublic {
			if idAddr, _, ok := d.keyStore.ResolveIdentity(rep.Address); ok && idAddr == target {
				matched = rep.Address
				matchedType = rep.AddressType
				found = true
				cancel()
				return
			}
		}
	})
	return matched, matchedType, found
}

func (d *Daemon) setupLinkSession(ctx context.Context, link *ble.Link, smp *ble.SMP, hintName string, forceDiscover bool) error {
	if smp != nil {
		go func() {
			for {
				select {
				case <-link.Closed():
					return
				case <-smp.SecurityRequests():
					encCtx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
					_ = smp.EnsureEncrypted(encCtx)
					cancel()
				}
			}
		}()
	}

	gatt := ble.NewGATTClient(link, smp, d.logger.Logf)
	_, _ = gatt.ExchangeMTU(ctx, 247)

	addrStr := link.PeerAddr.String()
	var services []ble.GATTService
	var reportMap []byte
	reportRefs := make(map[uint16][2]uint8)
	devName := hintName
	var manufacturer, modelNumber, firmwareRev, softwareRev, hardwareRev string
	var pnpRaw []byte
	usedCache := false

	if !forceDiscover {
		if cached, ok := d.gattCache.Get(addrStr); ok && cached.SchemaVersion >= ble.CurrentGATTCacheSchema && len(cached.Services) > 0 {
			usedCache = true
			services = cached.Services
			if cached.DeviceName != "" {
				devName = cached.DeviceName
			}
			manufacturer = cached.Manufacturer
			modelNumber = cached.ModelNumber
			firmwareRev = cached.FirmwareRev
			softwareRev = cached.SoftwareRev
			hardwareRev = cached.HardwareRev
			if cached.PnPHex != "" {
				pnpRaw, _ = hex.DecodeString(cached.PnPHex)
			}
			if cached.ReportMap != "" {
				reportMap, _ = hex.DecodeString(cached.ReportMap)
			}
			for h, ref := range cached.ReportRefs {
				reportRefs[h] = ref
			}
			d.logger.Logf("[GATT] Loaded cached handles for %s (%d services, model=%q)", addrStr, len(services), modelNumber)
		}
	}

	if len(services) == 0 {
		var err error
		services, err = gatt.DiscoverServiceTree(ctx)
		if err != nil {
			return fmt.Errorf("discover GATT services: %w", err)
		}
	}

	type hidCharCandidate struct {
		reportID    uint8
		valueHandle uint16
		cccdHandle  uint16
		props       uint8
	}
	var hidInputChars []hidCharCandidate
	var hidStartHandle, hidEndHandle uint16
	excludedHandles := make(map[uint16]bool)

	var hidCtrlPtHandle uint16
	var hidProtoModeHandle uint16
	var reportMapHandle uint16
	var batteryValHandle, batteryCCCD uint16
	var nameHandle, mfgHandle, modelHandle, fwHandle, swHandle, hwHandle, pnpHandle uint16
	var atvvTxHandle, atvvAudioVal, atvvAudioCCCD, atvvCtrlVal, atvvCtrlCCCD uint16
	var atvvTxWithRsp bool

	atvvSvcUUID := ble.MustParseUUID(g9n9n.ATVVServiceUUID)
	atvvTxUUID := ble.MustParseUUID(g9n9n.ATVVTransmitUUID)
	atvvAudioUUID := ble.MustParseUUID(g9n9n.ATVVAudioUUID)
	atvvCtrlUUID := ble.MustParseUUID(g9n9n.ATVVControlUUID)

	var svcSummaries []string
	for _, svc := range services {
		svcSummaries = append(svcSummaries, fmt.Sprintf("%s@0x%04X..0x%04X", svc.UUID.String(), svc.StartHandle, svc.EndHandle))
		if svc.UUID == ble.UUIDHIDService {
			if hidStartHandle == 0 || svc.StartHandle < hidStartHandle {
				hidStartHandle = svc.StartHandle
			}
			if svc.EndHandle > hidEndHandle {
				hidEndHandle = svc.EndHandle
			}
		} else {
			for h := svc.StartHandle; h <= svc.EndHandle && h != 0; h++ {
				excludedHandles[h] = true
				if h == 0xFFFF {
					break
				}
			}
		}

		for _, ch := range svc.Chars {
			var cccd uint16
			var refHandle uint16
			for _, desc := range ch.Descriptors {
				if desc.UUID == ble.UUIDClientCharConfig {
					cccd = desc.Handle
				} else if desc.UUID == ble.UUIDReportReference {
					refHandle = desc.Handle
				}
			}

			switch {
			case svc.UUID == ble.UUIDGenericAccess && ch.UUID == ble.UUIDDeviceName:
				nameHandle = ch.ValueHandle
			case svc.UUID == ble.UUIDDeviceInformation && ch.UUID == ble.UUIDManufacturerName:
				mfgHandle = ch.ValueHandle
			case svc.UUID == ble.UUIDDeviceInformation && ch.UUID == ble.UUIDModelNumber:
				modelHandle = ch.ValueHandle
			case svc.UUID == ble.UUIDDeviceInformation && ch.UUID == ble.UUIDFirmwareRevision:
				fwHandle = ch.ValueHandle
			case svc.UUID == ble.UUIDDeviceInformation && ch.UUID == ble.UUIDSoftwareRevision:
				swHandle = ch.ValueHandle
			case svc.UUID == ble.UUIDDeviceInformation && ch.UUID == ble.UUIDHardwareRevision:
				hwHandle = ch.ValueHandle
			case svc.UUID == ble.UUIDDeviceInformation && ch.UUID == ble.UUIDPnPID:
				pnpHandle = ch.ValueHandle
			case svc.UUID == ble.UUIDBatteryService && ch.UUID == ble.UUIDBatteryLevel:
				batteryValHandle = ch.ValueHandle
				batteryCCCD = cccd
			case svc.UUID == ble.UUIDHIDService && ch.UUID == ble.UUIDReportMap:
				reportMapHandle = ch.ValueHandle
			case svc.UUID == ble.UUIDHIDService && ch.UUID == ble.UUIDHIDControlPoint:
				hidCtrlPtHandle = ch.ValueHandle
			case svc.UUID == ble.UUIDHIDService && ch.UUID == ble.UUIDProtocolMode:
				hidProtoModeHandle = ch.ValueHandle
			case svc.UUID == ble.UUIDHIDService:
				canNotify := (ch.Properties&(0x10|0x20)) != 0 || cccd != 0
				isReportChar := ch.UUID == ble.UUIDReport || ch.UUID == ble.UUIDBootKeyboardInput
				if !isReportChar && !canNotify {
					continue
				}
				rid := uint8(0)
				rtype := uint8(1)
				haveRef := false
				if refHandle != 0 {
					if cachedRef, ok := reportRefs[refHandle]; ok {
						rid = cachedRef[0]
						rtype = cachedRef[1]
						haveRef = true
					} else if refVal, err := gatt.ReadValue(ctx, refHandle); err == nil && len(refVal) >= 2 {
						rid = refVal[0]
						rtype = refVal[1]
						reportRefs[refHandle] = [2]uint8{rid, rtype}
						haveRef = true
					} else {
						d.logger.Logf("[HID] ReportRef 0x%04X read note (%v), keeping char 0x%04X subscribed with rid=0", refHandle, err, ch.ValueHandle)
					}
				}
				// Subscribe button Input reports (Report ID 0, 1, 2).
				// Skip Boot Mouse (0x2A33) and Mouse/Vendor reports (rid >= 3 on 0x011B hid_mouse) to avoid useless CCCD traffic.
				if (haveRef && rtype != 1) || (haveRef && rtype == 1 && rid >= 3) {
					continue
				}
				if !canNotify && rtype != 1 {
					continue
				}
				hidInputChars = append(hidInputChars, hidCharCandidate{
					reportID:    rid,
					valueHandle: ch.ValueHandle,
					cccdHandle:  cccd,
					props:       ch.Properties,
				})
			case svc.UUID == atvvSvcUUID && ch.UUID == atvvTxUUID:
				atvvTxHandle = ch.ValueHandle
				atvvTxWithRsp = (ch.Properties & 0x08) != 0
			case svc.UUID == atvvSvcUUID && ch.UUID == atvvAudioUUID:
				atvvAudioVal = ch.ValueHandle
				atvvAudioCCCD = cccd
			case svc.UUID == atvvSvcUUID && ch.UUID == atvvCtrlUUID:
				atvvCtrlVal = ch.ValueHandle
				atvvCtrlCCCD = cccd
			}
		}
	}

	if nameHandle != 0 && devName == "" {
		if raw, err := gatt.ReadValue(ctx, nameHandle); err == nil && len(raw) > 0 {
			devName = strings.TrimRight(string(raw), "\x00 ")
		}
	}
	if mfgHandle != 0 && manufacturer == "" {
		if raw, err := gatt.ReadValue(ctx, mfgHandle); err == nil && len(raw) > 0 {
			manufacturer = strings.TrimSpace(strings.Trim(string(raw), "\x00"))
		}
	}
	if modelHandle != 0 && modelNumber == "" {
		if raw, err := gatt.ReadValue(ctx, modelHandle); err == nil && len(raw) > 0 {
			modelNumber = strings.TrimSpace(strings.Trim(string(raw), "\x00"))
		}
	}
	if fwHandle != 0 && firmwareRev == "" {
		if raw, err := gatt.ReadValue(ctx, fwHandle); err == nil && len(raw) > 0 {
			firmwareRev = strings.TrimSpace(strings.Trim(string(raw), "\x00"))
		}
	}
	if swHandle != 0 && softwareRev == "" {
		if raw, err := gatt.ReadValue(ctx, swHandle); err == nil && len(raw) > 0 {
			softwareRev = strings.TrimSpace(strings.Trim(string(raw), "\x00"))
		}
	}
	if hwHandle != 0 && hardwareRev == "" {
		if raw, err := gatt.ReadValue(ctx, hwHandle); err == nil && len(raw) > 0 {
			hardwareRev = strings.TrimSpace(strings.Trim(string(raw), "\x00"))
		}
	}
	if pnpHandle != 0 && len(pnpRaw) == 0 {
		if raw, err := gatt.ReadValue(ctx, pnpHandle); err == nil && len(raw) >= 7 {
			pnpRaw = raw
		}
	}
	var vid, pid, hidVer uint16
	var hasPnP bool
	var pnpIDStr, hidVerStr string
	if v, p, ver, ok := g9n9n.ParsePnPID(pnpRaw); ok {
		vid, pid, hidVer, hasPnP = v, p, ver, true
		pnpIDStr = fmt.Sprintf("%04X:%04X", vid, pid)
		hidVerStr = fmt.Sprintf("0x%04X", ver)
		d.logger.Logf("[GATT] Hardware: name=%q mfg=%q model=%q fw=%q sw=%q hw=%q pnp=%s hidVer=%s", devName, manufacturer, modelNumber, firmwareRev, softwareRev, hardwareRev, pnpIDStr, hidVerStr)
	} else {
		d.logger.Logf("[GATT] Hardware: name=%q mfg=%q model=%q fw=%q sw=%q hw=%q (no PnP)", devName, manufacturer, modelNumber, firmwareRev, softwareRev, hardwareRev)
	}
	hasATVVChars := atvvTxHandle != 0 && atvvAudioVal != 0 && atvvCtrlVal != 0
	hwProfile := g9n9n.ClassifyRemoteHardware(vid, pid, hidVer, hasPnP, modelNumber, firmwareRev, softwareRev, hardwareRev, manufacturer, hasATVVChars)
	d.logger.Logf("[GATT] Layout: hidRange=0x%04X..0x%04X services=[%s]", hidStartHandle, hidEndHandle, strings.Join(svcSummaries, ", "))

	if len(reportMap) == 0 && reportMapHandle != 0 {
		if rm, err := gatt.ReadValue(ctx, reportMapHandle); err == nil {
			reportMap = rm
			d.logger.Logf("[HID] Read ReportMap (%d bytes, indexed=%v)", len(reportMap), g9n9n.UsesIndexedConsumerLayout(reportMap))
		} else {
			d.logger.Logf("[HID] ReportMap read note: %v (multi-format payload decoder remains active)", err)
		}
	}

	_ = d.gattCache.Put(addrStr, ble.CachedDeviceGATT{
		SchemaVersion: ble.CurrentGATTCacheSchema,
		DeviceName:    devName,
		Manufacturer:  manufacturer,
		ModelNumber:   modelNumber,
		FirmwareRev:   firmwareRev,
		SoftwareRev:   softwareRev,
		HardwareRev:   hardwareRev,
		PnPHex:        hex.EncodeToString(pnpRaw),
		ReportMap:     hex.EncodeToString(reportMap),
		ReportRefs:    reportRefs,
		Services:      services,
	})

	parser := g9n9n.NewHIDParser(reportMap)
	parser.SetDeviceIdentity(modelNumber, hidVer)

	var atvvSess *g9n9n.ATVVSession
	if hasATVVChars {
		cfg := d.GetConfig()
		atvvSess = g9n9n.NewATVVSession(func(cmd []byte) error {
			wctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
			defer cancel()
			return gatt.WriteValue(wctx, atvvTxHandle, cmd, atvvTxWithRsp)
		}, d.logger.Logf)
		atvvSess.Jieli011B = hwProfile.IsJieli011B
		atvvSess.CompatHoldOnly = hwProfile.CompatHoldOnly
		atvvSess.Mode = cfg.VoiceMode
		atvvSess.SetGainDB(cfg.VoiceGainDB)
		atvvSess.MinDuration = time.Duration(cfg.VoiceMinMS) * time.Millisecond
		atvvSess.MaxDuration = time.Duration(cfg.VoiceMaxS) * time.Second
		atvvSess.OnVoicePreparing = func() {
			d.setVoiceState("preparing", "麦克风准备中…")
		}
		atvvSess.OnVoiceStart = func(handsFree bool) {
			if handsFree {
				d.setVoiceState("recording", "正在录音 · 再按一次结束")
			} else {
				d.setVoiceState("recording", "正在录音…")
			}
			go d.warmupASR()
		}
		atvvSess.OnVoiceCancelled = func() {
			d.setVoiceState("idle", "已取消录音")
		}
		atvvSess.OnVoiceError = func(reason string) {
			d.setVoiceState("error", reason)
		}
		atvvSess.BeginCapture = func(rate int) *g9n9n.VoiceCapture {
			// Pin the destination for this recording, even if the user switches services.
			speech := d.GetConfig().ASR
			capture := &g9n9n.VoiceCapture{}
			var stream *asr.Stream
			if speech.Live() {
				stream = d.ASRClient.Start(speech, rate)
				capture.Push = stream.Push
				capture.Abort = stream.Abort
			}
			capture.Complete = func(wav []byte, dur time.Duration, _ bool) {
				go d.recognizeVoice(wav, dur, speech, stream)
			}
			return capture
		}
	}

	// Activate HID service (Exit Suspend + Report Protocol Mode)
	if hidCtrlPtHandle != 0 {
		_ = gatt.WriteValue(ctx, hidCtrlPtHandle, []byte{0x01}, false)
	}
	if hidProtoModeHandle != 0 {
		_ = gatt.WriteValue(ctx, hidProtoModeHandle, []byte{0x01}, false)
	}

	isCacheStale := func(err error) bool {
		if !usedCache || err == nil {
			return false
		}
		var attErr *ble.ATTError
		return errors.As(err, &attErr) && attErr.IsInvalidHandle()
	}

	var diagMu sync.Mutex
	loggedFormats := make(map[string]bool)
	unknownCount := 0
	loggedUnknown := make(map[string]bool)

	handleHIDPayload := func(handle uint16, rid uint8, val []byte) {
		evs, ok := parser.ParseReport(rid, val)
		if !ok {
			diagMu.Lock()
			if unknownCount < 24 {
				sample := hex.EncodeToString(val)
				if len(val) > 16 {
					sample = "<omitted>"
				}
				key := fmt.Sprintf("0x%04X:%d:%s", handle, len(val), sample)
				if !loggedUnknown[key] {
					loggedUnknown[key] = true
					unknownCount++
					if len(val) == 2 || (len(val) == 3 && val[2] == 0) {
						u16 := uint16(val[0]) | (uint16(val[1]) << 8)
						d.logger.Logf("[HID] Unmapped usage=0x%04X handle=0x%04X rid=%d len=%d hex=%s", u16, handle, rid, len(val), sample)
					} else {
						d.logger.Logf("[HID] Unrecognized notification handle=0x%04X rid=%d len=%d hex=%s", handle, rid, len(val), sample)
					}
				}
			}
			diagMu.Unlock()
			return
		}
		if len(evs) > 0 {
			fmtName := parser.LastFormat()
			diagMu.Lock()
			fkey := fmt.Sprintf("0x%04X:%s", handle, fmtName)
			firstSeen := !loggedFormats[fkey]
			if firstSeen {
				loggedFormats[fkey] = true
			}
			diagMu.Unlock()
			if firstSeen {
				d.logger.Logf("[HID] Format locked on handle=0x%04X rid=%d format=%s len=%d sample=%x", handle, rid, fmtName, len(val), val)
			}
		}
		for _, ev := range evs {
			if ev.Button == g9n9n.BtnVoice {
				if atvvSess != nil {
					atvvSess.NotifyVoiceKeyEdge(ev.Pressed)
				}
				continue
			}
			d.gestures.Handle(ev)
		}
	}

	// Fallback range handler: catch button notifications from any unsubscribed handle inside 0x1812 (mirrors Remote Buddy ETW hidRange)
	gatt.OnUnhandledNotification = func(handle uint16, val []byte) {
		if excludedHandles[handle] {
			return
		}
		if hidStartHandle != 0 && (handle < hidStartHandle || handle > hidEndHandle) {
			return
		}
		handleHIDPayload(handle, 0, val)
	}

	// Subscribe HID input reports
	for _, rep := range hidInputChars {
		rid := rep.reportID
		vh := rep.valueHandle
		if err := gatt.SubscribeWithProps(ctx, vh, rep.cccdHandle, rep.props, func(val []byte) {
			handleHIDPayload(vh, rid, val)
		}); err != nil {
			if isCacheStale(err) {
				d.logger.Logf("[GATT] Cached handle 0x%04X stale, invalidating cache and rediscovering", rep.cccdHandle)
				_ = d.gattCache.Delete(addrStr)
				return d.setupLinkSession(ctx, link, smp, hintName, true)
			}
			d.logger.Logf("[HID] Subscribe report %d (handle=0x%04X cccd=0x%04X) warning: %v", rid, vh, rep.cccdHandle, err)
		} else {
			d.logger.Logf("[HID] Subscribed report %d (handle=0x%04X cccd=0x%04X props=0x%02X)", rid, vh, rep.cccdHandle, rep.props)
		}
	}

	// Subscribe Battery level
	batt := -1
	if batteryValHandle != 0 {
		if batteryCCCD != 0 {
			_ = gatt.Subscribe(ctx, batteryValHandle, batteryCCCD, func(val []byte) {
				if len(val) >= 1 && val[0] <= 100 {
					d.stateMu.Lock()
					d.batteryLevel = int(val[0])
					d.stateMu.Unlock()
				}
			})
		}
		if raw, err := gatt.ReadValue(ctx, batteryValHandle); err == nil && len(raw) >= 1 && raw[0] <= 100 {
			batt = int(raw[0])
		}
	}

	// Subscribe ATVV Audio + Control & request capabilities
	voiceReady := false
	if atvvSess != nil {
		audioSubErr := gatt.Subscribe(ctx, atvvAudioVal, atvvAudioCCCD, atvvSess.HandleAudio)
		if audioSubErr != nil {
			if isCacheStale(audioSubErr) {
				d.logger.Logf("[GATT] Cached ATVV handle stale, invalidating cache and rediscovering")
				_ = d.gattCache.Delete(addrStr)
				return d.setupLinkSession(ctx, link, smp, hintName, true)
			}
			d.logger.Logf("[ATVV] Subscribe audio failed: %v", audioSubErr)
		}
		ctrlSubErr := gatt.Subscribe(ctx, atvvCtrlVal, atvvCtrlCCCD, atvvSess.HandleControl)
		if ctrlSubErr != nil {
			if isCacheStale(ctrlSubErr) {
				d.logger.Logf("[GATT] Cached ATVV ctrl handle stale, invalidating cache and rediscovering")
				_ = d.gattCache.Delete(addrStr)
				return d.setupLinkSession(ctx, link, smp, hintName, true)
			}
			d.logger.Logf("[ATVV] Subscribe control failed: %v", ctrlSubErr)
		}
		if _, err := atvvSess.RequestCapabilities(3 * time.Second); err != nil {
			d.logger.Logf("[ATVV] GET_CAPS note (%v), accepting remote-initiated 16kHz ADPCM sessions", err)
			voiceReady = (audioSubErr == nil && ctrlSubErr == nil)
		} else {
			voiceReady = true
		}
	}

	hwProfile = g9n9n.ClassifyRemoteHardware(vid, pid, hidVer, hasPnP, modelNumber, firmwareRev, softwareRev, hardwareRev, manufacturer, voiceReady)

	d.stateMu.Lock()
	d.activeLink = link
	d.activeGATT = gatt
	d.activeATVV = atvvSess
	d.activeParser = parser
	d.activeAddr = addrStr
	d.activeName = devName
	d.activeMfg = manufacturer
	d.activeModel = modelNumber
	d.activeFW = firmwareRev
	d.activeSW = softwareRev
	d.activeHW = hardwareRev
	d.activePnPID = pnpIDStr
	d.activeHIDVer = hidVerStr
	d.activeProfile = hwProfile
	d.batteryLevel = batt
	d.voiceReady = voiceReady
	d.voiceState = "idle"
	d.lastError = ""
	d.stateMu.Unlock()

	d.logger.Logf("[BT] Ready: %s (%s) badge=%q model=%q hid=%s fw=%s battery=%d%% voiceReady=%v handsFree=%v hidChars=%d",
		devName, addrStr, hwProfile.Badge, modelNumber, hidVerStr, firmwareRev, batt, voiceReady, hwProfile.HandsFreeSupported, len(hidInputChars))
	d.notifyBTState(true, addrStr, devName)
	if voiceReady {
		go d.warmupASR()
	}

	// Monitor disconnect
	go func() {
		<-link.Closed()
		d.logger.Logf("[BT] Disconnected from %s: %v", addrStr, link.CloseErr())
		if atvvSess != nil {
			atvvSess.Shutdown()
		}
		d.gestures.Reset()
		d.clearActiveSession(link)
		d.wakeReconnect()
	}()

	return nil
}

func (d *Daemon) clearActiveSession(link *ble.Link) {
	var addr, name string
	wasActive := false
	d.stateMu.Lock()
	if link != nil && d.activeLink == link {
		wasActive = true
		addr = d.activeAddr
		name = d.activeName
		d.activeLink = nil
		d.activeGATT = nil
		d.activeATVV = nil
		d.activeParser = nil
		d.activeMfg = ""
		d.activeModel = ""
		d.activeFW = ""
		d.activeSW = ""
		d.activeHW = ""
		d.activePnPID = ""
		d.activeHIDVer = ""
		d.activeProfile = g9n9n.RemoteHardwareProfile{}
		d.voiceReady = false
		d.voiceState = "idle"
		d.batteryLevel = -1
	}
	d.stateMu.Unlock()
	if wasActive {
		d.notifyBTState(false, addr, name)
	}
}

func (d *Daemon) notifyBTState(connected bool, addr, name string) {
	d.enqueueKO(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 900*time.Millisecond)
		defer cancel()
		_ = d.koClient().SendBTState(ctx, connected, addr, name)
	})
}

func (d *Daemon) setVoiceState(state, msg string) {
	d.stateMu.Lock()
	d.voiceState = state
	if state == "no_speech" {
		d.voiceState = "idle"
	}
	d.stateMu.Unlock()
	d.enqueueKO(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 1200*time.Millisecond)
		defer cancel()
		if err := d.koClient().SendVoiceState(ctx, state, msg); err != nil {
			d.logger.Logf("[KOReader] voice state %s delivery failed: %v", state, err)
		}
	})
}

func (d *Daemon) warmupASR() {
	if d.ASRClient == nil {
		return
	}
	cfg := d.GetConfig()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	d.ASRClient.Warmup(ctx, cfg.ASR)
}

func (d *Daemon) recognizeVoice(wav []byte, dur time.Duration, speech asr.Config, stream *asr.Stream) {
	d.setVoiceState("recognizing", "正在识别语音...")
	start := time.Now()
	budget := time.Duration(speech.TimeoutS) * time.Second
	if budget <= 0 {
		budget = 20 * time.Second
	}
	if stream == nil {
		adaptive := 2 * (15*time.Second + time.Duration(len(wav)/6000)*time.Second)
		budget = min(150*time.Second, max(budget+2*time.Second, adaptive))
	}
	ctx, cancel := context.WithTimeout(context.Background(), budget)
	defer cancel()
	d.logger.Logf("[ASR] %s live=%t audio=%v budget=%v", speech.Preset, stream != nil, dur.Round(10*time.Millisecond), budget)
	var text string
	var err error
	if stream != nil {
		text, err = stream.Finish(ctx)
	} else {
		text, err = d.ASRClient.Transcribe(ctx, speech, wav)
	}
	elapsed := time.Since(start).Milliseconds()
	if err != nil {
		d.setLastError(err.Error())
		d.logger.Logf("[ASR] Error (%dms): %v", elapsed, err)
		if errors.Is(err, context.DeadlineExceeded) {
			d.setVoiceState("error", fmt.Sprintf("已录音 %.1f 秒，识别请求在 %d 秒内未完成", dur.Seconds(), int(budget.Seconds())))
		} else {
			d.setVoiceState("error", "识别失败: "+err.Error())
		}
		return
	}
	if text == "" {
		d.logger.Logf("[ASR] Empty transcript (%dms)", elapsed)
		d.setVoiceState("no_speech", fmt.Sprintf("已录音 %.1f 秒，识别服务未返回文字。", dur.Seconds()))
		return
	}

	d.stateMu.Lock()
	d.lastTranscript = text
	d.lastASRMs = elapsed
	d.voiceState = "idle"
	d.lastError = ""
	d.stateMu.Unlock()

	d.logger.Logf("[ASR] completed in %dms (audio=%v)", elapsed, dur)
	koCtx, koCancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer koCancel()
	if err := d.koClient().SendVoiceText(koCtx, text, dur.Milliseconds(), elapsed); err != nil {
		d.logger.Logf("[KOReader] deliver voice text error: %v", err)
	}
}

func (d *Daemon) TriggerMappedAction(btn g9n9n.Button, g g9n9n.Gesture) error {
	key := string(btn) + ":" + string(g)
	d.cfgMu.RLock()
	action := d.cfg.KeyMap[key]
	ko := d.ko
	d.cfgMu.RUnlock()
	if strings.TrimSpace(action) == "" {
		return nil
	}
	if action == "KRemoteToggleMicrophone" {
		d.stateMu.Lock()
		session, ready := d.activeATVV, d.voiceReady
		d.stateMu.Unlock()
		if session == nil || !ready {
			err := errors.New("遥控器麦克风尚未就绪")
			d.setVoiceState("error", err.Error())
			return err
		}
		err := session.ToggleMappedMicrophone()
		if err != nil {
			d.setVoiceState("error", err.Error())
		}
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 1200*time.Millisecond)
	defer cancel()
	return ko.SendEventWithKey(ctx, action, key)
}

func (d *Daemon) TestASR(ctx context.Context) (string, int64, error) {
	cfg := d.GetConfig()
	// Build 0.5s silent 16kHz WAV to verify endpoint reachability, TLS, proxy, and API key
	samples := make([]int16, 8000)
	wav := g9n9n.EncodeWAV(samples, 16000)
	start := time.Now()
	text, err := d.ASRClient.Transcribe(ctx, cfg.ASR, wav)
	elapsed := time.Since(start).Milliseconds()
	if err != nil && (strings.HasPrefix(cfg.ASR.Preset, "qwen") || cfg.ASR.Preset == "paraformer" || cfg.ASR.Preset == "xfyun") {
		d.logger.Logf("[ASR] %s test failed (%dms): %v", cfg.ASR.Preset, elapsed, err)
	}
	return text, elapsed, err
}

func (d *Daemon) DisconnectActive(ctx context.Context, manual bool) {
	d.cancelPendingConnect()
	d.connectMu.Lock()
	defer d.finishManualOperation()
	d.disconnectActiveLocked(ctx, manual)
}

func (d *Daemon) disconnectActiveLocked(ctx context.Context, manual bool) {
	d.stateMu.Lock()
	if manual {
		d.manualHold = true
	}
	link := d.activeLink
	atvv := d.activeATVV
	d.stateMu.Unlock()

	if atvv != nil {
		atvv.Shutdown()
	}
	if link != nil {
		if err := link.Disconnect(ctx); err == nil {
			select {
			case <-link.Closed():
			case <-ctx.Done():
			case <-time.After(1 * time.Second):
			}
		}
		select {
		case <-link.Closed():
		default:
			link.ForceClose(errors.New("disconnected locally"))
		}
		d.clearActiveSession(link)
	}
}

func (d *Daemon) ForgetDevice(ctx context.Context, addrStr string) error {
	d.cancelPendingConnect()
	d.connectMu.Lock()
	d.disconnectActiveLocked(ctx, true)
	d.connectMu.Unlock()
	if addrStr != "" {
		_ = d.keyStore.Delete(addrStr)
		_ = d.gattCache.Delete(addrStr)
	}
	cfg := d.GetConfig()
	kept := make([]PairedDevice, 0, len(cfg.Devices))
	for _, dev := range cfg.Devices {
		if addrStr == "" || !strings.EqualFold(dev.Address, addrStr) {
			if addrStr == "" {
				_ = d.keyStore.Delete(dev.Address)
				_ = d.gattCache.Delete(dev.Address)
			} else {
				kept = append(kept, dev)
			}
		}
	}
	cfg.Devices = kept
	return d.UpdateConfig(cfg)
}

func (d *Daemon) savePairedDevice(dev PairedDevice) {
	cfg := d.GetConfig()
	updated := false
	for i := range cfg.Devices {
		if strings.EqualFold(cfg.Devices[i].Address, dev.Address) {
			cfg.Devices[i] = dev
			updated = true
			break
		}
	}
	if !updated {
		cfg.Devices = append([]PairedDevice{dev}, cfg.Devices...)
	}
	_ = d.UpdateConfig(cfg)
}

func (d *Daemon) wakeReconnect() {
	select {
	case d.reconnWakeCh <- struct{}{}:
	default:
	}
}

func (d *Daemon) setSuspended(sleep bool) {
	if sleep {
		d.Suspend()
	} else {
		d.Resume()
	}
}

// Suspend pauses background initiation and asynchronously disconnects any active
// BLE session so the remote enters standby and no zombie link survives deep sleep.
// User-initiated manualHold state is preserved across suspend/resume.
func (d *Daemon) Suspend() {
	d.stateMu.Lock()
	already := d.suspended
	d.suspended = true
	cancel := d.autoCancel
	if already {
		d.stateMu.Unlock()
		if cancel != nil {
			cancel()
		}
		return
	}
	d.powerSeq++
	seq := d.powerSeq
	hasLink := d.activeLink != nil
	d.stateMu.Unlock()

	if cancel != nil {
		cancel()
	}
	if hasLink {
		d.logger.Logf("[BT] System suspend: releasing active remote link")
		go d.teardownOnSuspend(seq)
	} else {
		d.logger.Logf("[BT] System suspend: pausing auto-reconnect")
	}
}

func (d *Daemon) teardownOnSuspend(seq uint64) {
	select {
	case <-d.stopReconnCh:
		return
	default:
	}
	d.connectMu.Lock()
	defer d.connectMu.Unlock()

	d.stateMu.Lock()
	stillSuspended := d.suspended && d.powerSeq == seq
	hasLink := d.activeLink != nil
	d.stateMu.Unlock()
	if !stillSuspended || !hasLink {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 900*time.Millisecond)
	defer cancel()
	d.disconnectActiveLocked(ctx, false)
}

// Resume exits system suspension, evicts any stale pre-sleep BLE session (even if
// /suspend did not arrive before kernel freeze), marks the HCI controller for
// post-sleep reset/reopen, and wakes the auto-reconnect worker.
func (d *Daemon) Resume() {
	now := time.Now()
	d.stateMu.Lock()
	wasSuspended := d.suspended
	kernelSlept := d.hasKernelSleptLocked()
	recentlyResumed := !d.lastResumeAt.IsZero() && now.Sub(d.lastResumeAt) < 2*time.Second
	if !wasSuspended && !kernelSlept && recentlyResumed {
		d.stateMu.Unlock()
		d.wakeReconnect()
		return
	}
	d.suspended = false
	d.lastResumeAt = now
	d.powerSeq++
	seq := d.powerSeq
	if d.hci != nil {
		d.needsHCIRecovery = true
	}
	hasStaleLink := d.activeLink != nil
	d.stateMu.Unlock()

	d.logger.Logf("[BT] System resume: recovering Bluetooth controller and auto-reconnect")
	if hasStaleLink || kernelSlept {
		d.cancelPendingConnect()
	}
	go d.recoverOnResume(seq)
}

func (d *Daemon) recoverOnResume(seq uint64) {
	select {
	case <-d.stopReconnCh:
		return
	default:
	}
	d.connectMu.Lock()
	d.stateMu.Lock()
	if d.suspended || d.powerSeq != seq {
		d.stateMu.Unlock()
		d.connectMu.Unlock()
		return
	}
	link := d.activeLink
	atvv := d.activeATVV
	kernelSlept := d.hasKernelSleptLocked()
	d.stateMu.Unlock()

	if atvv != nil {
		atvv.Shutdown()
	}
	if link != nil {
		if kernelSlept {
			link.ForceClose(errors.New("stale BLE link dropped after deep sleep"))
			d.clearActiveSession(link)
		} else {
			ctx, cancel := context.WithTimeout(context.Background(), 600*time.Millisecond)
			d.disconnectActiveLocked(ctx, false)
			cancel()
		}
	}

	_, hasAuto := d.autoTarget()
	d.stateMu.Lock()
	needStandaloneInit := !hasAuto && (d.hci == nil || d.needsHCIRecovery || d.hasKernelSleptLocked())
	d.stateMu.Unlock()
	if needStandaloneInit {
		ctx, cancel := context.WithTimeout(context.Background(), 6*time.Second)
		_, _ = d.ensureHCI(ctx)
		cancel()
	}
	d.connectMu.Unlock()
	d.wakeReconnect()
}

func (d *Daemon) autoTarget() (PairedDevice, bool) {
	d.cfgMu.RLock()
	defer d.cfgMu.RUnlock()
	for _, dev := range d.cfg.Devices {
		if dev.AutoConnect {
			return dev, true
		}
	}
	return PairedDevice{}, false
}

// Only an unsuccessful connection needs a timer. Link loss, config changes,
// resume and completion of manual operations signal the sleeping worker.
func (d *Daemon) reconnectLoop() {
	var retry <-chan time.Time
	var lastAddr string
	failures := 0
	for {
		select {
		case <-d.stopReconnCh:
			return
		case <-retry:
		case <-d.reconnWakeCh:
			failures = 0
		}
		retry = nil
		target, ok := d.autoTarget()
		if !ok || !d.connectMu.TryLock() {
			continue
		}
		d.stateMu.Lock()
		if d.suspended || d.activeLink != nil || d.manualHold || d.scanning {
			d.stateMu.Unlock()
			d.connectMu.Unlock()
			continue
		}
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		d.autoCancel = cancel
		d.stateMu.Unlock()
		if !strings.EqualFold(lastAddr, target.Address) {
			lastAddr = target.Address
			d.logger.Logf("[BT] Auto-reconnect armed for %s (%s)", target.Name, target.Address)
		}
		start := time.Now()
		mode := fastReconnect
		if failures >= 3 {
			mode = idleReconnect
		}
		err := d.connectDeviceLocked(ctx, target, mode)
		cancel()
		d.stateMu.Lock()
		d.autoCancel = nil
		suspended := d.suspended
		d.stateMu.Unlock()
		d.connectMu.Unlock()
		if err != nil && !suspended {
			failures++
			// Keep the gap short for remotes advertising for just 1–2s.
			// Throttle immediate controller errors to avoid a tight retry loop.
			delay := 150 * time.Millisecond
			if time.Since(start) < time.Second {
				delay = time.Second
			}
			retry = time.After(delay)
		}
	}
}
