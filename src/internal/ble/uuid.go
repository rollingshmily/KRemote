package ble

import (
	"encoding/binary"
	"encoding/hex"
	"fmt"
	"strings"
)

// UUID represents a 16-bit or 128-bit Bluetooth UUID.
// Internally stored in standard 128-bit big-endian representation (with Bluetooth Base UUID for 16-bit UUIDs).
type UUID [16]byte

var btBaseUUIDSuffix = [12]byte{0x00, 0x00, 0x10, 0x00, 0x80, 0x00, 0x00, 0x80, 0x5F, 0x9B, 0x34, 0xFB}

func UUID16(v uint16) UUID {
	var u UUID
	binary.BigEndian.PutUint16(u[2:4], v)
	copy(u[4:], btBaseUUIDSuffix[:])
	return u
}

func MustParseUUID(s string) UUID {
	u, err := ParseUUID(s)
	if err != nil {
		panic(err)
	}
	return u
}

func ParseUUID(s string) (UUID, error) {
	var u UUID
	clean := strings.TrimSpace(strings.TrimPrefix(strings.ToLower(s), "0x"))
	clean = strings.ReplaceAll(clean, "-", "")
	switch len(clean) {
	case 4:
		b, err := hex.DecodeString(clean)
		if err != nil {
			return u, fmt.Errorf("invalid 16-bit UUID %q: %w", s, err)
		}
		return UUID16(binary.BigEndian.Uint16(b)), nil
	case 8:
		b, err := hex.DecodeString(clean)
		if err != nil {
			return u, fmt.Errorf("invalid 32-bit UUID %q: %w", s, err)
		}
		copy(u[0:4], b)
		copy(u[4:], btBaseUUIDSuffix[:])
		return u, nil
	case 32:
		b, err := hex.DecodeString(clean)
		if err != nil {
			return u, fmt.Errorf("invalid 128-bit UUID %q: %w", s, err)
		}
		copy(u[:], b)
		return u, nil
	default:
		return u, fmt.Errorf("invalid UUID length %q", s)
	}
}

func UUIDFromLE(b []byte) (UUID, error) {
	var u UUID
	switch len(b) {
	case 2:
		return UUID16(binary.LittleEndian.Uint16(b)), nil
	case 16:
		for i := 0; i < 16; i++ {
			u[i] = b[15-i]
		}
		return u, nil
	default:
		return u, fmt.Errorf("unexpected LE UUID byte length %d", len(b))
	}
}

func (u UUID) LEBytes() []byte {
	if u.Is16Bit() {
		out := make([]byte, 2)
		binary.LittleEndian.PutUint16(out, u.Short16())
		return out
	}
	out := make([]byte, 16)
	for i := 0; i < 16; i++ {
		out[i] = u[15-i]
	}
	return out
}

func (u UUID) Is16Bit() bool {
	if u[0] != 0 || u[1] != 0 {
		return false
	}
	for i := 0; i < 12; i++ {
		if u[4+i] != btBaseUUIDSuffix[i] {
			return false
		}
	}
	return true
}

func (u UUID) Short16() uint16 {
	return binary.BigEndian.Uint16(u[2:4])
}

func (u UUID) String() string {
	if u.Is16Bit() {
		return fmt.Sprintf("%04X", u.Short16())
	}
	return fmt.Sprintf("%08X-%04X-%04X-%04X-%012X",
		binary.BigEndian.Uint32(u[0:4]),
		binary.BigEndian.Uint16(u[4:6]),
		binary.BigEndian.Uint16(u[6:8]),
		binary.BigEndian.Uint16(u[8:10]),
		u[10:16],
	)
}

// Standard GATT UUIDs
var (
	UUIDPrimaryService       = UUID16(0x2800)
	UUIDSecondaryService     = UUID16(0x2801)
	UUIDCharacteristic       = UUID16(0x2803)
	UUIDClientCharConfig     = UUID16(0x2902)
	UUIDReportReference      = UUID16(0x2908)
	UUIDGenericAccess        = UUID16(0x1800)
	UUIDDeviceName           = UUID16(0x2A00)
	UUIDDeviceInformation    = UUID16(0x180A)
	UUIDManufacturerName     = UUID16(0x2A29)
	UUIDModelNumber          = UUID16(0x2A24)
	UUIDFirmwareRevision     = UUID16(0x2A26)
	UUIDHardwareRevision     = UUID16(0x2A27)
	UUIDSoftwareRevision     = UUID16(0x2A28)
	UUIDPnPID                = UUID16(0x2A50)
	UUIDBatteryService       = UUID16(0x180F)
	UUIDBatteryLevel         = UUID16(0x2A19)
	UUIDHIDService           = UUID16(0x1812)
	UUIDBootKeyboardInput    = UUID16(0x2A22)
	UUIDProtocolMode         = UUID16(0x2A4E)
	UUIDReport               = UUID16(0x2A4D)
	UUIDReportMap            = UUID16(0x2A4B)
	UUIDHIDInformation       = UUID16(0x2A4A)
	UUIDHIDControlPoint      = UUID16(0x2A4C)
)
