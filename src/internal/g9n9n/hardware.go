package g9n9n

import (
	"fmt"
	"strings"
)

// RemoteTier categorizes a connected remote's hardware lineage and voice capabilities.
type RemoteTier string

const (
	RemoteTierOriginal         RemoteTier = "original"           // Genuine Google 0x0110 (full hold + hands-free)
	RemoteTierOriginal15s      RemoteTier = "original_15s"       // Genuine Google 0x0110 A3/26.5 (~15s hold cap, hands-free ok via 0C 01)
	RemoteTierOriginal266      RemoteTier = "original_266"       // Genuine Google 0x0110 A0/26.6 (hold + hands-free, ~32fps frame-drop risk on some hosts)
	RemoteTierOriginalHoldOnly RemoteTier = "original_hold_only" // Genuine Google 0x0110 A0/26.7-GLOBAL (rejects all host MIC_OPEN with 0C 0F FF: hold-only)
	RemoteTierCompatHoldOnly   RemoteTier = "compat_hold_only"   // Compatible/clone ATVV remote (0x011B Jieli, ZTKA-IR57): hold-to-talk only
	RemoteTierOtherATVV        RemoteTier = "other_atvv"         // Other standard ATVV voice remote
	RemoteTierNoVoice          RemoteTier = "no_voice"           // HID-only or broken-ATVV remote (e.g. GY3LE ZTKA-IR57 FW 26.5)
)

// RemoteHardwareProfile summarizes a connected remote's hardware identity and supported voice gestures.
type RemoteHardwareProfile struct {
	PnPID              string     `json:"pnp_id,omitempty"`
	HIDVersion         string     `json:"hid_version,omitempty"`
	Tier               RemoteTier `json:"remote_tier"`
	Badge              string     `json:"remote_badge"`
	Summary            string     `json:"remote_summary"`
	IsJieli011B        bool       `json:"is_jieli_011b"`
	CompatHoldOnly     bool       `json:"compat_hold_only"`
	HandsFreeSupported bool       `json:"hands_free_supported"`
}

// ClassifyRemoteHardware identifies original Google G9N9N remotes vs third-party compatible/clone units
// from GATT Device Information Service (0x180A) attributes and ATVV availability.
func ClassifyRemoteHardware(vid, pid, hidVer uint16, hasPnP bool, model, fw, sw, hw, manufacturer string, hasATVV bool) RemoteHardwareProfile {
	var p RemoteHardwareProfile
	if hasPnP {
		p.PnPID = fmt.Sprintf("%04X:%04X", vid, pid)
		p.HIDVersion = fmt.Sprintf("0x%04X", hidVer)
	}

	mLower := strings.ToLower(strings.TrimSpace(model))
	fwTrim := strings.TrimSpace(fw)
	fwLower := strings.ToLower(fwTrim)
	swTrim := strings.TrimSpace(sw)
	swLower := strings.ToLower(swTrim)
	mfgLower := strings.ToLower(strings.TrimSpace(manufacturer))
	_ = hw

	// 1. Zhuhai Jieli 0x011B compatible/clone G9N9N (e.g. 18D1:9450, hidVer=0x011B, model="hid_mouse", fw="0.0.1")
	isJieli := hidVer == HIDVersionJieliCompat ||
		mLower == "hid_mouse" ||
		strings.Contains(mfgLower, "jieli") ||
		(vid == VendorIDGoogle && pid == ProductIDG9N9N && fwTrim == "0.0.1")
	if isJieli {
		p.IsJieli011B = true
		if !hasATVV {
			p.Tier = RemoteTierNoVoice
			p.Badge = "兼容款 · 杰理无语音版"
			p.Summary = "兼容/山寨款 (杰理方案) · 未检测到 ATVV 语音通道，仅支持按键"
			return p
		}
		p.Tier = RemoteTierCompatHoldOnly
		p.CompatHoldOnly = true
		p.HandsFreeSupported = false
		p.Badge = "兼容款 · 杰理 0x011B"
		p.Summary = "兼容/山寨款 (杰理 0x011B / hid_mouse) · 仅支持「按住语音键说话」，不支持单点免提"
		return p
	}

	// 2. ZTKA-IR57 / 18D1:9451 variants
	if strings.EqualFold(strings.TrimSpace(model), DISModelZTKAIR57) {
		if strings.HasPrefix(fwLower, "26.5") || !hasATVV {
			p.Tier = RemoteTierNoVoice
			p.Badge = "兼容款 · GY3LE 无语音"
			p.Summary = "GY3LE 兼容款 (ZTKA-IR57 / FW 26.5) · 固件无麦克风音频流，不支持语音输入"
			return p
		}
		p.Tier = RemoteTierCompatHoldOnly
		p.CompatHoldOnly = true
		p.HandsFreeSupported = false
		p.Badge = "兼容款 · ZTKA-IR57"
		p.Summary = "兼容款 (泰凌微 ZTKA-IR57 · 8kHz 窄带) · 仅支持「按住语音键说话」，不支持单点免提"
		return p
	}

	// 3. Remotes without ATVV voice service
	if !hasATVV {
		p.Tier = RemoteTierNoVoice
		p.Badge = "普通蓝牙遥控 · 无语音"
		p.Summary = "普通蓝牙 HID 遥控器 · 未提供 ATVV 语音服务，仅支持翻页与快捷键"
		return p
	}

	// 4. Genuine Google G9N9N (VID:PID 18D1:9450, HID 0x0110, or Google Inc. A0/A3 FW 26.x)
	isGoogleOriginal := (vid == VendorIDGoogle && pid == ProductIDG9N9N && hidVer == HIDVersionOriginal) ||
		(strings.Contains(mfgLower, "google") && (mLower == "a0" || mLower == "a3" || strings.HasPrefix(fwLower, "26.") || strings.HasPrefix(swLower, "26."))) ||
		((mLower == "a0" || mLower == "a3") && (strings.HasPrefix(fwLower, "26.") || strings.HasPrefix(swLower, "26.")))
	if isGoogleOriginal {
		// A0 / 26.7-GLOBAL rejects all 4 host MIC_OPEN variants with 0C 0F FF (hold-to-talk only; 26.7-JP remains unaffected)
		if strings.Contains(swLower, "26.7-global") || strings.Contains(fwLower, "26.7-global") {
			p.Tier = RemoteTierOriginalHoldOnly
			p.CompatHoldOnly = true
			p.HandsFreeSupported = false
			p.Badge = "原装 G9N9N (26.7-GLOBAL)"
			p.Summary = "原装 Google G9N9N (A0 / 26.7-GLOBAL 批次) · 固件拒绝主机开麦，仅支持「按住语音键说话」"
			return p
		}
		p.HandsFreeSupported = true
		if strings.HasPrefix(fwLower, "26.5") || strings.HasPrefix(swLower, "26.5") {
			p.Tier = RemoteTierOriginal15s
			p.Badge = "原装 G9N9N (A3/26.5)"
			p.Summary = "原装 Google G9N9N (A3 / FW 26.5 批次) · 支持单点免提与按住说话（按住固件限 ~15 秒）"
			return p
		}
		if strings.HasPrefix(fwLower, "26.6") || strings.HasPrefix(swLower, "26.6") {
			p.Tier = RemoteTierOriginal266
			p.Badge = "原装 G9N9N (A0/26.6)"
			p.Summary = "原装 Google G9N9N (A0 / FW 26.6 批次) · 支持按住说话与单点免提（部分主机存在蓝牙音频掉帧风险，建议实测长句）"
			return p
		}
		fwTag := fwTrim
		if swTrim != "" && !strings.EqualFold(swTrim, fwTrim) {
			fwTag = swTrim
		}
		if fwTag == "" {
			fwTag = "0x0110"
		} else {
			fwTag = "FW " + fwTag
		}
		p.Tier = RemoteTierOriginal
		p.Badge = "原装 G9N9N (" + fwTag + ")"
		p.Summary = fmt.Sprintf("原装正品 Google G9N9N (%s) · 全功能支持「按住说话」与「单点免提」", fwTag)
		return p
	}

	// 5. Other standard ATVV voice remotes (e.g. genuine Google TV Streamer 18D1:9451 non-ZTKA, RC001/RC003, T1)
	p.Tier = RemoteTierOtherATVV
	p.HandsFreeSupported = true
	if vid == VendorIDGoogle && pid == ProductIDGoogleStreamer {
		p.Badge = "Google TV 语音遥控"
		p.Summary = "Google TV 语音遥控器 (18D1:9451) · 支持 ATVV 语音输入"
	} else {
		p.Badge = "ATVV 语音遥控器"
		p.Summary = "标准 ATVV 蓝牙语音遥控器 · 支持按住说话与单点免提"
	}
	return p
}
