package g9n9n

import (
	"bytes"
	"encoding/binary"
	"strings"
)

const (
	VendorIDGoogle           uint16 = 0x18D1
	ProductIDG9N9N           uint16 = 0x9450
	ProductIDGoogleStreamer  uint16 = 0x9451
	HIDVersionOriginal       uint16 = 0x0110
	HIDVersionJieliCompat    uint16 = 0x011B
	DISModelZTKAIR57                = "ZTKA-IR57"
)

// Button identifies a logical remote button.
type Button string

const (
	BtnUp         Button = "up"
	BtnDown       Button = "down"
	BtnLeft       Button = "left"
	BtnRight      Button = "right"
	BtnOK         Button = "ok"
	BtnBack       Button = "back"
	BtnHome       Button = "home"
	BtnVolumeUp   Button = "volume_up"
	BtnVolumeDown Button = "volume_down"
	BtnMute       Button = "mute"
	BtnYouTube    Button = "youtube"
	BtnNetflix    Button = "netflix"
	BtnInput      Button = "input"
	BtnPower      Button = "power"
	BtnPlayPause  Button = "play_pause"
	BtnVoice      Button = "voice"
)

// ButtonEvent represents a press/release edge transition for a logical button.
type ButtonEvent struct {
	Button  Button
	Pressed bool
}

// Note: Every 16-bit Consumer Usage below has low byte >= 0x21 (33),
// which is mathematically disjoint from Report 1 indices 0x01..0x11 (1..17).
var consumerButtons = map[uint16]Button{
	0x0042: BtnUp,
	0x0043: BtnDown,
	0x0044: BtnLeft,
	0x0045: BtnRight,
	0x0041: BtnOK,
	0x0080: BtnOK, // Consumer Selection
	0x0224: BtnBack,
	0x0223: BtnHome,
	0x00E9: BtnVolumeUp,
	0x00EA: BtnVolumeDown,
	0x00E2: BtnMute,
	0x0077: BtnYouTube,
	0x018A: BtnYouTube,
	0x0196: BtnYouTube,
	0x0078: BtnNetflix,
	0x0183: BtnNetflix,
	0x0192: BtnNetflix,
	0x0194: BtnNetflix,
	0x0079: BtnInput, // Custom / Star key mapped to Input slot by default
	0x007A: BtnInput,
	0x022A: BtnInput, // Google TV Streamer Star / Favorites key
	0x0182: BtnInput, // AL Programmable / Bookmarks
	0x0189: BtnInput,
	0x0087: BtnInput, // Media Selection
	0x0088: BtnInput, // Media Select Computer
	0x0089: BtnInput, // Media Select TV (G9N9N TV Input / Source key)
	0x008D: BtnInput, // Media Select Program Guide
	0x0093: BtnInput, // Media Select Tuner
	0x0096: BtnInput, // Media Select Tape
	0x0097: BtnInput, // Media Select Cable
	0x0098: BtnInput, // Media Select Satellite
	0x01BB: BtnInput, // AL AV Capture / Input Source
	0x01BC: BtnInput,
	0x0065: BtnInput, // Snapshot / Info
	0x0225: BtnInput,
	0x019E: BtnPower, // Terminal Lock / Screensaver (G9N9N Power)
	0x0030: BtnPower, // Standard HID Consumer Power
	0x0032: BtnPower, // Standard HID Consumer Sleep
	0x0034: BtnPower,
	0x00CD: BtnPlayPause,
	0x0221: BtnVoice, // AC Search
	0x00CF: BtnVoice, // Voice Command
}

// USB HID Keyboard/Keypad Page (0x07) keycodes emitted on Report ID 1 (8-byte boot keyboard report)
// by compatible BLE remotes (including Jieli 0x011B hid_mouse and Android TV HID remotes).
var keyboardButtons = map[uint8]Button{
	0x52: BtnUp,
	0x51: BtnDown,
	0x50: BtnLeft,
	0x4F: BtnRight,
	0x28: BtnOK,    // Enter
	0x58: BtnOK,    // Keypad Enter
	0x2C: BtnOK,    // Space
	0x29: BtnBack,  // Escape
	0x2A: BtnBack,  // Backspace
	0xF1: BtnBack,  // Android Back
	0x4A: BtnHome,  // Home
	0x7F: BtnMute,  // Keyboard Mute
	0x80: BtnVolumeUp,
	0x81: BtnVolumeDown,
	0x66: BtnPower, // Keyboard Power
	0x65: BtnInput, // Keyboard Application / Context Menu
	0x76: BtnInput, // Keyboard Menu
	0x3A: BtnInput, // F1 (common BLE TV Input / Source)
	0x3B: BtnYouTube,
	0x3C: BtnNetflix,
	0x3D: BtnInput, // F4 (TV Input / Source on compatible remotes)
	0x44: BtnInput, // F11
	0x45: BtnInput, // F12
}

// 0x011B Report ID 2 trailing Numeric Key Pad (Button Page 0x09, Usages 1..10) fallback mapping.
var jieliPadButtons = map[uint8]Button{
	0x01: BtnInput,
	0x02: BtnYouTube,
	0x03: BtnNetflix,
	0x04: BtnMute,
	0x05: BtnPower,
}

// ZTKA-IR57 compact Telink compatible remote key tables (18D1:9451, DIS 2A24 = "ZTKA-IR57").
var ztkaReport2Buttons = map[uint16]Button{
	0x0001: BtnUp,
	0x0002: BtnDown,
	0x0003: BtnLeft,
	0x0004: BtnRight,
	0x0005: BtnOK,
	0x0006: BtnBack,
	0x0007: BtnHome,
	0x0009: BtnMute,
	0x000A: BtnYouTube,
	0x000B: BtnNetflix,
	0x000C: BtnPower,
	0x000D: BtnInput,
}

var ztkaReport1VolumeButtons = map[uint8]Button{
	0x01: BtnVolumeUp,
	0x02: BtnVolumeDown,
}

// IndexedConsumerLayout describes a parsed 8-bit indexed Consumer Control collection.
type IndexedConsumerLayout struct {
	ReportID    uint8
	Usages      []uint16
	ReportCount int
}

// IndexedConsumerDescriptor is the Report 1 HID descriptor prefix used by G9N9N 0x0110/26.2/26.7/26.0.
var IndexedConsumerDescriptor = []byte{
	0x05, 0x0c, 0x09, 0x01, 0xa1, 0x01, 0x85, 0x01,
	0x0a, 0x9e, 0x01, 0x09, 0xcd, 0x09, 0x42, 0x09, 0x43,
	0x09, 0x44, 0x09, 0x45, 0x09, 0x41, 0x09, 0xe2,
	0x0a, 0x21, 0x02, 0x0a, 0x23, 0x02, 0x0a, 0x24, 0x02,
	0x09, 0xe9, 0x09, 0xea, 0x09, 0x77, 0x09, 0x78,
	0x09, 0x79, 0x09, 0x89, 0x15, 0x01, 0x25, 0x11,
	0x95, 0x02, 0x75, 0x08, 0x81, 0x00, 0xc0,
}

var indexedConsumerUsages = []uint16{
	0x019e, 0x00cd, 0x0042, 0x0043, 0x0044, 0x0045,
	0x0041, 0x00e2, 0x0221, 0x0223, 0x0224, 0x00e9,
	0x00ea, 0x0077, 0x0078, 0x0079, 0x0089,
}

var requiredDPadAndOKUsages = []uint16{0x0041, 0x0042, 0x0043, 0x0044, 0x0045}

// IsCandidateName checks if a BLE advertising/GAP name looks like a Google G9N9N or GY3LE remote.
func IsCandidateName(raw string) bool {
	s := strings.TrimSpace(strings.ToLower(raw))
	s = strings.ReplaceAll(s, "_", " ")
	s = strings.ReplaceAll(s, "-", " ")
	switch s {
	case "chromecast", "chromecast remote", "chromecast voice remote", "chromecast 遥控器", "g9n9n",
		"google tv remote", "google tv streamer remote", "google tv streamer voice remote", "google tv 遥控器", "gy3le":
		return true
	}
	return strings.Contains(s, "chromecast") || strings.Contains(s, "g9n9n") || strings.Contains(s, "gy3le")
}

// ParseIndexedConsumerLayout dynamically parses a HID Report Descriptor for G9N9N's 8-bit indexed Consumer Control layout.
func ParseIndexedConsumerLayout(descriptor []byte) *IndexedConsumerLayout {
	if len(descriptor) == 0 {
		return nil
	}
	if len(descriptor) >= len(IndexedConsumerDescriptor) && bytes.HasPrefix(descriptor, IndexedConsumerDescriptor) {
		usages := append([]uint16(nil), indexedConsumerUsages...)
		return &IndexedConsumerLayout{ReportID: 1, Usages: usages, ReportCount: 2}
	}

	idx := 0
	var usagePage uint32
	var reportID uint32
	var reportSize, reportCount int
	var hasLogMin, hasLogMax bool
	var logMin, logMax int32
	var localUsages []uint16
	collectionDepth := 0
	inConsumerApp := false
	seenConsumerApp := false
	var matched *IndexedConsumerLayout

	readUnsigned := func(off, sz int) uint32 {
		var v uint32
		for i := 0; i < sz; i++ {
			v |= uint32(descriptor[off+i]) << (8 * i)
		}
		return v
	}
	readSigned := func(off, sz int) int32 {
		switch sz {
		case 1:
			return int32(int8(descriptor[off]))
		case 2:
			raw := uint16(descriptor[off]) | (uint16(descriptor[off+1]) << 8)
			return int32(int16(raw))
		case 4:
			return int32(readUnsigned(off, 4))
		default:
			return 0
		}
	}

	for idx < len(descriptor) {
		hdr := descriptor[idx]
		if hdr == 0xFE {
			return nil
		}
		szCode := int(hdr & 0x03)
		sz := szCode
		if szCode == 3 {
			sz = 4
		}
		off := idx + 1
		if off+sz > len(descriptor) {
			return nil
		}
		tag := hdr & 0xFC
		idx = off + sz

		switch tag {
		case 0x04: // Usage Page
			usagePage = readUnsigned(off, sz)
		case 0x84: // Report ID
			reportID = readUnsigned(off, sz)
		case 0x14: // Logical Minimum
			logMin = readSigned(off, sz)
			hasLogMin = true
		case 0x24: // Logical Maximum
			logMax = readSigned(off, sz)
			hasLogMax = true
		case 0x74: // Report Size
			reportSize = int(readUnsigned(off, sz))
		case 0x94: // Report Count
			reportCount = int(readUnsigned(off, sz))
		case 0x08: // Usage (Local)
			u := uint16(readUnsigned(off, sz))
			if inConsumerApp && usagePage == 0x0C {
				localUsages = append(localUsages, u)
			} else if !inConsumerApp {
				localUsages = []uint16{u}
			}
		case 0xA0: // Collection
			colType := readUnsigned(off, sz)
			if collectionDepth == 0 && !seenConsumerApp && usagePage == 0x0C && colType == 0x01 &&
				len(localUsages) > 0 && localUsages[len(localUsages)-1] == 0x0001 {
				inConsumerApp = true
				seenConsumerApp = true
				localUsages = nil
			}
			collectionDepth++
		case 0xC0: // End Collection
			collectionDepth--
			if collectionDepth <= 0 {
				if inConsumerApp {
					return matched
				}
				collectionDepth = 0
			}
			localUsages = nil
		case 0x80: // Input
			flags := readUnsigned(off, sz)
			if inConsumerApp && matched == nil && (flags&0x03) == 0 &&
				reportSize == 8 && hasLogMin && logMin == 1 &&
				hasLogMax && int(logMax) == len(localUsages) &&
				reportCount >= 1 && reportCount <= 4 && reportID > 0 && reportID <= 0xFF &&
				containsAllUsages(localUsages, requiredDPadAndOKUsages) {
				cp := append([]uint16(nil), localUsages...)
				matched = &IndexedConsumerLayout{
					ReportID:    uint8(reportID),
					Usages:      cp,
					ReportCount: reportCount,
				}
			}
			localUsages = nil
		case 0x90, 0xB0: // Output / Feature
			localUsages = nil
		}
	}
	return matched
}

func containsAllUsages(haystack, needles []uint16) bool {
	set := make(map[uint16]bool, len(haystack))
	for _, u := range haystack {
		set[u] = true
	}
	for _, n := range needles {
		if !set[n] {
			return false
		}
	}
	return true
}

// UsesIndexedConsumerLayout returns true if the HID Report Map contains an indexed consumer layout.
func UsesIndexedConsumerLayout(descriptor []byte) bool {
	return ParseIndexedConsumerLayout(descriptor) != nil
}

// IsZTKAIR57Model checks if DIS Model Number (0x2A24) identifies a ZTKA-IR57 Telink compatible remote.
func IsZTKAIR57Model(modelNumber string) bool {
	clean := strings.TrimSpace(strings.Trim(modelNumber, "\x00"))
	return strings.EqualFold(clean, DISModelZTKAIR57)
}

// ParsePnPID parses GATT Device Information PnP ID (0x2A50).
func ParsePnPID(data []byte) (vendorID, productID, version uint16, ok bool) {
	if len(data) < 7 {
		return 0, 0, 0, false
	}
	vendorID = binary.LittleEndian.Uint16(data[1:3])
	productID = binary.LittleEndian.Uint16(data[3:5])
	version = binary.LittleEndian.Uint16(data[5:7])
	return vendorID, productID, version, true
}

// HIDParser tracks active buttons and decodes raw GATT HID reports across all G9N9N/0x011B/GY3LE/ZTKA firmware revisions.
// Aligned with Remote Buddy (macOS & Windows) multi-batch G9N9N decoders.
type HIDParser struct {
	indexedLayout bool
	layout        *IndexedConsumerLayout
	isZTKA        bool
	hidVersion    uint16
	active        map[Button]bool
	lastFormat    string
}

func NewHIDParser(reportMap []byte) *HIDParser {
	p := &HIDParser{
		active: make(map[Button]bool),
	}
	p.SetReportMap(reportMap)
	return p
}

func (p *HIDParser) SetReportMap(reportMap []byte) {
	p.layout = ParseIndexedConsumerLayout(reportMap)
	p.indexedLayout = p.layout != nil
}

func (p *HIDParser) SetDeviceIdentity(modelNumber string, hidVersion uint16) {
	p.isZTKA = IsZTKAIR57Model(modelNumber)
	if hidVersion != 0 {
		p.hidVersion = hidVersion
	}
}

func (p *HIDParser) LastFormat() string {
	return p.lastFormat
}

// ParseReport decodes a GATT HID Input Report payload and returns button press/release edge events.
func (p *HIDParser) ParseReport(reportID uint8, data []byte) ([]ButtonEvent, bool) {
	pressedSet, fmtName, ok := p.decodeButtons(reportID, data)
	if !ok {
		return nil, false
	}
	p.lastFormat = fmtName

	var events []ButtonEvent
	// Emit releases first
	for btn := range p.active {
		if !pressedSet[btn] {
			delete(p.active, btn)
			events = append(events, ButtonEvent{Button: btn, Pressed: false})
		}
	}
	// Emit presses
	for btn := range pressedSet {
		if !p.active[btn] {
			p.active[btn] = true
			events = append(events, ButtonEvent{Button: btn, Pressed: true})
		}
	}
	return events, true
}

func (p *HIDParser) Reset() []ButtonEvent {
	var events []ButtonEvent
	for btn := range p.active {
		events = append(events, ButtonEvent{Button: btn, Pressed: false})
	}
	p.active = make(map[Button]bool)
	return events
}

func (p *HIDParser) usagesTable() []uint16 {
	if p.layout != nil && len(p.layout.Usages) > 0 {
		return p.layout.Usages
	}
	return indexedConsumerUsages
}

func (p *HIDParser) decodeButtons(reportID uint8, data []byte) (map[Button]bool, string, bool) {
	if len(data) == 0 {
		return nil, "", false
	}

	// 1. ZTKA-IR57 Telink compact protocol (only when DIS 2A24 == "ZTKA-IR57" to avoid colliding with G9N9N indices)
	if p.isZTKA {
		if set, fmtName, ok := decodeZTKAReport(reportID, data); ok {
			return set, fmtName, true
		}
		return nil, "", false
	}

	usages := p.usagesTable()

	// 2. 8-byte report: disambiguate Windows Indexed8Byte [code, 0,0,0,0,0,0,0] vs USB Boot Keyboard [mod, 0x00, k0..k5]
	if len(data) == 8 {
		if isAllZero(data) {
			return map[Button]bool{}, "Release8Byte", true
		}
		if isAllZero(data[1:]) {
			code := data[0]
			if int(code) <= len(usages) {
				if btn, ok := consumerButtons[usages[int(code)-1]]; ok {
					return map[Button]bool{btn: true}, "Indexed8Byte", true
				}
			}
		}
		// Standard 8-byte USB HID Keyboard report: [modifiers, reserved(0x00), key0..key5]
		if data[1] == 0x00 {
			set := make(map[Button]bool)
			for _, kc := range data[2:8] {
				if kc == 0 {
					continue
				}
				btn, ok := keyboardButtons[kc]
				if !ok {
					return nil, "", false
				}
				set[btn] = true
			}
			if len(set) > 0 {
				return set, "Keyboard8Byte", true
			}
		}
		return nil, "", false
	}

	// 2b. 9-byte Report ID 1 prefixed USB HID Keyboard report: [0x01, modifiers, 0x00, key0..key5]
	if len(data) == 9 && data[0] == 0x01 && data[2] == 0x00 {
		if isAllZero(data[1:]) {
			return map[Button]bool{}, "Keyboard9ByteRelease", true
		}
		set := make(map[Button]bool)
		for _, kc := range data[3:9] {
			if kc == 0 {
				continue
			}
			btn, ok := keyboardButtons[kc]
			if !ok {
				return nil, "", false
			}
			set[btn] = true
		}
		if len(set) > 0 {
			return set, "Keyboard9Byte", true
		}
	}

	// 3. Filter non-button packets: ATVV AudioSync/GetCaps (0x0A, >=7B) and 4+ byte mouse motion packets on Report ID 3
	if len(data) >= 7 && data[0] == 0x0A {
		return nil, "", false
	}
	if reportID == 3 && len(data) >= 4 {
		return nil, "", false
	}

	// 4. 1-byte short indexed report: [code] or [0x00] release (A0 / FW 26.7, 26.7-JP, 0x0110 / FW 26.0)
	if len(data) == 1 {
		code := data[0]
		if code == 0 {
			return map[Button]bool{}, "Indexed1ByteRelease", true
		}
		if int(code) <= len(usages) {
			if btn, ok := consumerButtons[usages[int(code)-1]]; ok {
				return map[Button]bool{btn: true}, "Indexed1Byte", true
			}
		}
		return nil, "", false
	}

	// 5. 2-byte report: universally disambiguates Indexed2Byte (0x0110) vs ConsumerUsage2Byte (0x011B Jieli hid_mouse)
	// regardless of what Report ID the GATT characteristic's 0x2908 descriptor declared!
	// Mathematical guarantee: Indexed codes are 0x01..0x11 (<=17), whereas all Consumer Usage low bytes are >= 0x21 (33).
	if len(data) == 2 {
		if data[0] == 0 && data[1] == 0 {
			return map[Button]bool{}, "Release2Byte", true
		}
		// Indexed2Byte requires data[0] >= 1 (avoids misinterpreting ATVV AUDIO_STOP [0x00, 0x02] as Play/Pause)
		if p.hidVersion != HIDVersionJieliCompat &&
			data[0] >= 1 && int(data[0]) <= len(usages) && int(data[1]) <= len(usages) {
			if set, ok := decodeIndexedSlice(data, usages); ok && len(set) > 0 {
				return set, "Indexed2Byte", true
			}
		}
		// 0x011B Jieli ConsumerUsage2Byte: 16-bit little-endian Consumer Usage [lo, hi] (e.g. 42 00 = Up, 24 02 = Back)
		usage := binary.LittleEndian.Uint16(data[0:2])
		if btn, ok := consumerButtons[usage]; ok {
			return map[Button]bool{btn: true}, "ConsumerUsage2Byte", true
		}
		return nil, "", false
	}

	// 6. 3-byte report: handles ReportId3Byte ([0x01, i1, i2] or [0x02, lo, hi]) AND 0x011B ConsumerUsage3Byte ([lo, hi, 0x00])
	if len(data) == 3 {
		if data[0] == 0 && data[1] == 0 && data[2] == 0 {
			return map[Button]bool{}, "ConsumerUsage3ByteRelease", true
		}
		// Explicit Report ID 1 prefix: [0x01, idx1, idx2]
		if data[0] == 0x01 && int(data[1]) <= len(usages) && int(data[2]) <= len(usages) {
			if set, ok := decodeIndexedSlice(data[1:], usages); ok {
				return set, "ReportId1_3Byte", true
			}
		}
		// Explicit Report ID 2 prefix: [0x02, lo, hi]
		if data[0] == 0x02 {
			if data[1] == 0 && data[2] == 0 {
				return map[Button]bool{}, "ReportId2_3ByteRelease", true
			}
			usage := binary.LittleEndian.Uint16(data[1:3])
			if btn, ok := consumerButtons[usage]; ok {
				return map[Button]bool{btn: true}, "ReportId2_3Byte", true
			}
		}
		// 0x011B compliant 3-byte Consumer Usage without Report ID: [lo, hi, 0x00]
		if data[2] == 0x00 {
			usage := binary.LittleEndian.Uint16(data[0:2])
			if btn, ok := consumerButtons[usage]; ok {
				return map[Button]bool{btn: true}, "ConsumerUsage3Byte", true
			}
		}
		// 0x011B Report ID 2 trailing Numeric Key Pad sub-collection: [0x00, 0x00, btnIdx(1..10)]
		if data[0] == 0x00 && data[1] == 0x00 {
			if btn, ok := jieliPadButtons[data[2]]; ok {
				return map[Button]bool{btn: true}, "ConsumerPad3Byte", true
			}
		}
		return nil, "", false
	}

	// 7. 4-byte padded Report ID 2 ([0x02, lo, hi, 0x00]) or multi-slot even-length 16-bit LE Consumer Usage array
	if len(data) == 4 && data[0] == 0x02 && data[3] == 0x00 {
		if data[1] == 0 && data[2] == 0 {
			return map[Button]bool{}, "ReportId2_4ByteRelease", true
		}
		usage := binary.LittleEndian.Uint16(data[1:3])
		if btn, ok := consumerButtons[usage]; ok {
			return map[Button]bool{btn: true}, "ReportId2_4Byte", true
		}
	}

	raw := data
	if len(raw) >= 3 && raw[0] == 0x02 && len(raw)%2 == 1 {
		raw = raw[1:]
	}
	if len(raw) >= 4 && len(raw)%2 == 0 {
		if isAllZero(raw) {
			return map[Button]bool{}, "MultiUsageRelease", true
		}
		set := make(map[Button]bool)
		for off := 0; off+1 < len(raw); off += 2 {
			u := binary.LittleEndian.Uint16(raw[off : off+2])
			if u == 0 {
				continue
			}
			btn, ok := consumerButtons[u]
			if !ok {
				// Reject arbitrary mouse/vendor multi-byte packets whose non-zero words are not valid Consumer Usages
				return nil, "", false
			}
			set[btn] = true
		}
		if len(set) > 0 {
			return set, "ConsumerUsageMulti", true
		}
	}

	return nil, "", false
}

func decodeIndexedSlice(slice []byte, usages []uint16) (map[Button]bool, bool) {
	for _, b := range slice {
		if int(b) > len(usages) {
			return nil, false
		}
	}
	set := make(map[Button]bool)
	for _, idx := range slice {
		if idx == 0 {
			continue
		}
		usage := usages[int(idx)-1]
		if btn, ok := consumerButtons[usage]; ok {
			set[btn] = true
		}
	}
	return set, true
}

func decodeZTKAReport(reportID uint8, data []byte) (map[Button]bool, string, bool) {
	b := data
	// 6-byte volume report (or 7-byte with leading Report ID 1)
	if len(b) == 7 && b[0] == 0x01 {
		b = b[1:]
	}
	if len(b) == 6 && (reportID == 0 || reportID == 1) {
		set := make(map[Button]bool)
		for _, v := range b {
			if v == 0 {
				continue
			}
			btn, ok := ztkaReport1VolumeButtons[v]
			if !ok {
				return nil, "", false
			}
			set[btn] = true
		}
		return set, "ZTKAVolume6Byte", true
	}

	// 2-byte compact key report (or 3-byte with leading Report ID 2)
	b = data
	if len(b) == 3 && b[0] == 0x02 {
		b = b[1:]
	}
	if len(b) == 2 && (reportID == 0 || reportID == 2) {
		code := binary.LittleEndian.Uint16(b[0:2])
		if code == 0 {
			return map[Button]bool{}, "ZTKACompactRelease", true
		}
		if btn, ok := ztkaReport2Buttons[code]; ok {
			return map[Button]bool{btn: true}, "ZTKACompact2Byte", true
		}
	}
	return nil, "", false
}

func isAllZero(b []byte) bool {
	for _, v := range b {
		if v != 0 {
			return false
		}
	}
	return true
}
