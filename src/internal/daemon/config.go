package daemon

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"

	"kremote/internal/asr"
	"kremote/internal/g9n9n"
	"kremote/internal/llm"
)

// PairedDevice represents a paired BLE remote stored in config.json.
type PairedDevice struct {
	Address     string `json:"address"`
	AddrType    uint8  `json:"addr_type"`
	Name        string `json:"name,omitempty"`
	AutoConnect bool   `json:"auto_connect"`
}

// PairedDeviceList tolerates Lua empty tables encoded as "{}" or "null",
// and always marshals empty/nil slices as "[]" (never JSON null, which KOReader rapidjson turns into userdata).
type PairedDeviceList []PairedDevice

func (l PairedDeviceList) MarshalJSON() ([]byte, error) {
	if len(l) == 0 {
		return []byte("[]"), nil
	}
	return json.Marshal([]PairedDevice(l))
}

func (l *PairedDeviceList) UnmarshalJSON(b []byte) error {
	s := strings.TrimSpace(string(b))
	if s == "" || s == "null" || s == "{}" {
		*l = []PairedDevice{}
		return nil
	}
	var out []PairedDevice
	if err := json.Unmarshal(b, &out); err != nil {
		return err
	}
	if out == nil {
		out = []PairedDevice{}
	}
	*l = out
	return nil
}

// KeyMapDict tolerates Lua empty tables encoded as "[]" or "null",
// and always marshals empty/nil maps as "{}" (never JSON null).
type KeyMapDict map[string]string

func (m KeyMapDict) MarshalJSON() ([]byte, error) {
	if len(m) == 0 {
		return []byte("{}"), nil
	}
	return json.Marshal(map[string]string(m))
}

func (m *KeyMapDict) UnmarshalJSON(b []byte) error {
	s := strings.TrimSpace(string(b))
	if s == "" || s == "null" || s == "[]" {
		*m = map[string]string{}
		return nil
	}
	var out map[string]string
	if err := json.Unmarshal(b, &out); err != nil {
		return err
	}
	if out == nil {
		out = map[string]string{}
	}
	*m = out
	return nil
}

// Config is the persistent configuration for kremote daemon.
type Config struct {
	ControlListen        string           `json:"control_listen"`
	KOReaderAddr         string           `json:"koreader_addr"`
	DataDir              string           `json:"data_dir"`
	DevicePath           string           `json:"device_path"`
	RestoreStockBTOnExit bool             `json:"restore_stock_bt_on_exit"`
	Devices              PairedDeviceList `json:"devices"`
	VoiceMode            g9n9n.VoiceMode  `json:"voice_mode"`
	VoiceGainDB          float64          `json:"voice_gain_db"`
	VoiceMinMS           int              `json:"voice_min_ms"`
	VoiceMaxS            int              `json:"voice_max_s"`
	LongPressMS          int              `json:"long_press_ms"`
	DoubleClickMS        int              `json:"double_click_ms"`
	ASR                  asr.Config       `json:"asr"`
	AI                   llm.Config       `json:"ai"`
	KeyMapVersion        int              `json:"key_map_version,omitempty"`
	KeyMap               KeyMapDict       `json:"key_map"`
}

func DefaultKeyMap() map[string]string {
	return map[string]string{
		"down:click":        "KRemoteNextHighlight",
		"up:click":          "KRemotePrevHighlight",
		"right:click":       "GotoViewRel/1",
		"left:click":        "GotoViewRel/-1",
		"volume_down:click": "DecreaseFlIntensity/1",
		"volume_up:click":   "IncreaseFlIntensity/1",
		"volume_down:long":  "DispatcherJSON:{\"decrease_frontlight_warmth\":1}",
		"volume_up:long":    "DispatcherJSON:{\"increase_frontlight_warmth\":1}",
		"ok:click":          "ShowMenu",
		"ok:long":           "FullRefresh",
		"back:click":        "Back",
		"home:click":        "Dispatcher:toggle_frontlight",
		"youtube:click":     "ToggleBookmark",
		"netflix:click":     "ShowToc",
		"mute:click":        "ShowToc",
		"mute:long":         "Dispatcher:book_description",
		"input:click":       "KRemoteToggleCursor",
		"input:long":        "Screenshot",
		"power:click":       "ShowMenu",
		"power:long":        "RequestSuspend",
	}
}

func DefaultConfig(dataDir string) Config {
	if dataDir == "" {
		dataDir = "/tmp/kremote_run"
	}
	return Config{
		ControlListen:        "127.0.0.1:8765",
		KOReaderAddr:         "127.0.0.1:8766",
		DataDir:              dataDir,
		DevicePath:           "/dev/stpbt",
		RestoreStockBTOnExit: false,
		Devices:              []PairedDevice{},
		VoiceMode:            g9n9n.VoiceModeSmartToggle,
		VoiceGainDB:          6.0,
		VoiceMinMS:           350,
		VoiceMaxS:            120,
		LongPressMS:          500,
		DoubleClickMS:        280,
		ASR: asr.Config{
			Preset:   "siliconflow",
			Endpoint: "https://api.siliconflow.cn/v1/audio/transcriptions",
			Model:    "FunAudioLLM/SenseVoiceSmall",
			Language: "zh",
			TimeoutS: 18,
		},
		AI: llm.Config{
			Preset:      "siliconflow",
			Handler:     "openai",
			Endpoint:    "https://api.siliconflow.cn/v1/chat/completions",
			Model:       "Qwen/Qwen2.5-7B-Instruct",
			Temperature: 0.7,
			MaxTokens:   4096,
			Stream:      true,
			Profiles:    llm.ProfileList{},
		},
		KeyMapVersion: 5,
		KeyMap:        DefaultKeyMap(),
	}
}

// isLegacyPluginRuntimeDir reports whether dir points inside the old in-plugin
// kremote.koplugin/runtime directory (which gets wiped on clean plugin upgrades).
func isLegacyPluginRuntimeDir(dir string) bool {
	if strings.TrimSpace(dir) == "" {
		return false
	}
	norm := strings.ToLower(filepath.ToSlash(filepath.Clean(dir)))
	return strings.Contains(norm, "kremote.koplugin/runtime")
}

func (c Config) WithDefaults(fallbackDataDir string) Config {
	def := DefaultConfig(fallbackDataDir)
	if c.ControlListen == "" {
		c.ControlListen = def.ControlListen
	}
	if c.KOReaderAddr == "" {
		c.KOReaderAddr = def.KOReaderAddr
	}
	if c.DataDir == "" || (fallbackDataDir != "" && !isLegacyPluginRuntimeDir(fallbackDataDir) && isLegacyPluginRuntimeDir(c.DataDir)) {
		c.DataDir = def.DataDir
	}
	if c.DevicePath == "" {
		c.DevicePath = def.DevicePath
	}
	if c.VoiceMode == "" {
		c.VoiceMode = def.VoiceMode
	}
	if c.VoiceMinMS <= 0 {
		c.VoiceMinMS = def.VoiceMinMS
	}
	if c.VoiceMaxS <= 0 {
		c.VoiceMaxS = def.VoiceMaxS
	}
	if c.LongPressMS <= 0 {
		c.LongPressMS = def.LongPressMS
	}
	if c.DoubleClickMS <= 0 {
		c.DoubleClickMS = def.DoubleClickMS
	}
	if c.ASR.Preset == "" {
		c.ASR.Preset = def.ASR.Preset
	}
	if c.ASR.TimeoutS <= 0 {
		c.ASR.TimeoutS = def.ASR.TimeoutS
	}
	if c.AI.Preset == "" {
		c.AI.Preset = def.AI.Preset
	}
	if c.AI.Handler == "" {
		c.AI.Handler = def.AI.Handler
	}
	if c.AI.Endpoint == "" {
		c.AI.Endpoint = def.AI.Endpoint
	}
	if c.AI.Model == "" {
		c.AI.Model = def.AI.Model
	}
	if c.AI.Temperature <= 0 {
		c.AI.Temperature = def.AI.Temperature
	}
	if c.AI.MaxTokens <= 0 {
		c.AI.MaxTokens = def.AI.MaxTokens
	}
	if c.AI.Profiles == nil {
		c.AI.Profiles = llm.ProfileList{}
	}
	if c.Devices == nil {
		c.Devices = []PairedDevice{}
	}
	if c.KeyMap == nil {
		c.KeyMap = DefaultKeyMap()
		c.KeyMapVersion = 5
	} else {
		if c.KeyMapVersion < 2 {
			if len(c.KeyMap) > 0 {
				// Upgrade unmodified v0.1.x default slots to v0.2.0+ cursor & highlight navigation defaults.
				if c.KeyMap["input:click"] == "" || c.KeyMap["input:click"] == "KRemoteVoicePrompt" {
					c.KeyMap["input:click"] = "KRemoteToggleCursor"
				}
				if c.KeyMap["input:long"] == "" {
					c.KeyMap["input:long"] = "KRemoteVoiceAI"
				}
				if c.KeyMap["mute:click"] == "" || c.KeyMap["mute:click"] == "FullRefresh" {
					c.KeyMap["mute:click"] = "KRemoteNextHighlight"
				}
				if c.KeyMap["mute:long"] == "" {
					c.KeyMap["mute:long"] = "KRemotePrevHighlight"
				}
			}
			c.KeyMapVersion = 2
		}
		if c.KeyMapVersion < 3 {
			if len(c.KeyMap) > 0 {
				// v0.2.8: OK 键已一步直达微信想法/AI百科弹窗，将旧版默认 mute:long=KRemoteInspectHighlight 升级为上一条循环切换
				if c.KeyMap["mute:long"] == "KRemoteInspectHighlight" {
					c.KeyMap["mute:long"] = "KRemotePrevHighlight"
				}
			}
			c.KeyMapVersion = 3
		}
		if c.KeyMapVersion < 4 {
			if len(c.KeyMap) > 0 {
				// v0.3.2: 阅读态默认左右翻页、上下循环切换本页上一条/下一条想法与 AI 百科（仅升级未改动的旧默认槽位）
				if c.KeyMap["down:click"] == "GotoViewRel/1" {
					c.KeyMap["down:click"] = "KRemoteNextHighlight"
				}
				if c.KeyMap["up:click"] == "GotoViewRel/-1" {
					c.KeyMap["up:click"] = "KRemotePrevHighlight"
				}
			}
			c.KeyMapVersion = 4
		}
		if c.KeyMapVersion < 5 {
			if len(c.KeyMap) > 0 {
				// 信源/星号键单击默认改为开关遥控光标选词/选句（仅升级未改动的旧默认 toggle_bookmark，保留自定义或主动留空）
				if c.KeyMap["input:click"] == "Dispatcher:toggle_bookmark" {
					c.KeyMap["input:click"] = "KRemoteToggleCursor"
				}
			}
			c.KeyMapVersion = 5
		}
	}
	return c
}

func LoadConfig(path string) (Config, error) {
	dataDir := filepath.Dir(path)
	cfg := DefaultConfig(dataDir)
	data, err := os.ReadFile(path)
	if err != nil {
		if os.IsNotExist(err) {
			return cfg, nil
		}
		return cfg, err
	}
	// Reset version & map before Unmarshal so:
	// 1) missing "key_map_version" in v0.1.x files stays 0 and triggers WithDefaults migration;
	// 2) keys explicitly unbound by the user in v0.2.x+ stay unbound instead of resurrecting from DefaultKeyMap.
	cfg.KeyMapVersion = 0
	cfg.KeyMap = nil
	if err := json.Unmarshal(data, &cfg); err != nil {
		return DefaultConfig(dataDir), err
	}
	prevVer := cfg.KeyMapVersion
	prevDataDir := cfg.DataDir
	out := cfg.WithDefaults(dataDir)
	if prevVer < out.KeyMapVersion || (prevDataDir != "" && prevDataDir != out.DataDir) {
		_ = SaveConfig(path, out)
	}
	return out, nil
}

func SaveConfig(path string, cfg Config) error {
	if path == "" {
		return nil
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	data, err := json.MarshalIndent(cfg, "", "  ")
	if err != nil {
		return err
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}
