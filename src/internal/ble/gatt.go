package ble

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sync"
	"time"
)

// ATT opcodes
const (
	attErrorRsp            uint8 = 0x01
	attExchangeMTUReq      uint8 = 0x02
	attExchangeMTURsp      uint8 = 0x03
	attFindInformationReq  uint8 = 0x04
	attFindInformationRsp  uint8 = 0x05
	attReadByTypeReq       uint8 = 0x08
	attReadByTypeRsp       uint8 = 0x09
	attReadReq             uint8 = 0x0A
	attReadRsp             uint8 = 0x0B
	attReadBlobReq         uint8 = 0x0C
	attReadBlobRsp         uint8 = 0x0D
	attReadByGroupTypeReq  uint8 = 0x10
	attReadByGroupTypeRsp  uint8 = 0x11
	attWriteReq            uint8 = 0x12
	attWriteRsp            uint8 = 0x13
	attHandleValueNotify   uint8 = 0x1B
	attHandleValueIndicate uint8 = 0x1D
	attHandleValueConfirm  uint8 = 0x1E
	attWriteCmd            uint8 = 0x52
)

// ATT error codes
const (
	attErrAttributeNotFound       uint8 = 0x0A
	attErrInsufficientAuth        uint8 = 0x05
	attErrInsufficientEncKeySize  uint8 = 0x0C
	attErrInsufficientEncryption  uint8 = 0x0F
)

// ATTError is returned when the GATT server replies with ATT Error Response.
type ATTError struct {
	ReqOpcode uint8
	Handle    uint16
	Code      uint8
}

func (e *ATTError) Error() string {
	return fmt.Sprintf("ATT error 0x%02X on req 0x%02X handle 0x%04X", e.Code, e.ReqOpcode, e.Handle)
}

func (e *ATTError) NeedsAuth() bool {
	return e.Code == attErrInsufficientAuth || e.Code == attErrInsufficientEncryption || e.Code == attErrInsufficientEncKeySize
}

func (e *ATTError) IsInvalidHandle() bool {
	return e.Code == 0x01 || e.Code == attErrAttributeNotFound
}

type GATTService struct {
	UUID        UUID   `json:"uuid"`
	StartHandle uint16 `json:"start_handle"`
	EndHandle   uint16 `json:"end_handle"`
	Chars       []GATTCharacteristic `json:"chars,omitempty"`
}

type GATTCharacteristic struct {
	UUID        UUID             `json:"uuid"`
	DeclHandle  uint16           `json:"decl_handle"`
	ValueHandle uint16           `json:"value_handle"`
	Properties  uint8            `json:"properties"`
	Descriptors []GATTDescriptor `json:"descriptors,omitempty"`
}

type GATTDescriptor struct {
	UUID   UUID   `json:"uuid"`
	Handle uint16 `json:"handle"`
}

type notifyEvent struct {
	handle uint16
	val    []byte
}

// GATTClient is a lightweight ATT/GATT client for a BLE Link.
type GATTClient struct {
	link  *Link
	smp   *SMP
	mtuMu sync.RWMutex
	mtu   int
	logf  func(string, ...any)

	reqMu    sync.Mutex
	rspCh    chan []byte
	notifyCh chan notifyEvent
	subMu    sync.RWMutex
	subs     map[uint16]func([]byte)
	OnUnhandledNotification func(handle uint16, val []byte)
	authMu   sync.Mutex
	timeout  time.Duration
}

func NewGATTClient(link *Link, smp *SMP, logf func(string, ...any)) *GATTClient {
	if logf == nil {
		logf = func(string, ...any) {}
	}
	c := &GATTClient{
		link:     link,
		smp:      smp,
		mtu:      23,
		logf:     logf,
		rspCh:    make(chan []byte, 4),
		notifyCh: make(chan notifyEvent, 256),
		subs:     make(map[uint16]func([]byte)),
		timeout:  8 * time.Second,
	}
	link.L2CAP().Register(cidATT, c.onPDU)
	go c.notifyLoop()
	return c
}

func (c *GATTClient) notifyLoop() {
	for {
		select {
		case ev := <-c.notifyCh:
			c.dispatchNotification(ev.handle, ev.val)
		case <-c.link.Closed():
			return
		}
	}
}

func (c *GATTClient) MTU() int {
	c.mtuMu.RLock()
	m := c.mtu
	c.mtuMu.RUnlock()
	return m
}

func (c *GATTClient) onPDU(pdu []byte) {
	if len(pdu) == 0 {
		return
	}
	op := pdu[0]
	switch op {
	case attHandleValueNotify:
		if len(pdu) < 3 {
			return
		}
		handle := binary.LittleEndian.Uint16(pdu[1:3])
		val := append([]byte(nil), pdu[3:]...)
		select {
		case c.notifyCh <- notifyEvent{handle: handle, val: val}:
		case <-c.link.Closed():
		default:
			c.logf("[GATT] notify queue full, dropping handle=0x%04X", handle)
		}
	case attHandleValueIndicate:
		if len(pdu) < 3 {
			return
		}
		handle := binary.LittleEndian.Uint16(pdu[1:3])
		val := append([]byte(nil), pdu[3:]...)
		_ = c.link.L2CAP().Send(cidATT, []byte{attHandleValueConfirm})
		select {
		case c.notifyCh <- notifyEvent{handle: handle, val: val}:
		case <-c.link.Closed():
		default:
			c.logf("[GATT] notify queue full, dropping indicate handle=0x%04X", handle)
		}
	default:
		cp := append([]byte(nil), pdu...)
		select {
		case c.rspCh <- cp:
		default:
		}
	}
}

func (c *GATTClient) dispatchNotification(handle uint16, val []byte) {
	c.subMu.RLock()
	cb := c.subs[handle]
	fallback := c.OnUnhandledNotification
	c.subMu.RUnlock()
	if cb != nil {
		cb(val)
	} else if fallback != nil {
		fallback(handle, val)
	}
}

func expectedATTRsp(reqOp uint8) uint8 {
	switch reqOp {
	case attExchangeMTUReq:
		return attExchangeMTURsp
	case attFindInformationReq:
		return attFindInformationRsp
	case attReadByTypeReq:
		return attReadByTypeRsp
	case attReadReq:
		return attReadRsp
	case attReadBlobReq:
		return attReadBlobRsp
	case attReadByGroupTypeReq:
		return attReadByGroupTypeRsp
	case attWriteReq:
		return attWriteRsp
	default:
		return 0
	}
}

func (c *GATTClient) roundTripOnce(ctx context.Context, req []byte) ([]byte, error) {
	c.reqMu.Lock()
	defer c.reqMu.Unlock()

	for {
		select {
		case <-c.rspCh:
		default:
			goto cleared
		}
	}
cleared:
	if err := c.link.L2CAP().Send(cidATT, req); err != nil {
		return nil, err
	}

	expRsp := expectedATTRsp(req[0])
	timer := time.NewTimer(c.timeout)
	defer timer.Stop()

	for {
		select {
		case rsp := <-c.rspCh:
			if len(rsp) == 0 {
				continue
			}
			if rsp[0] == attErrorRsp && len(rsp) >= 5 {
				if rsp[1] != req[0] {
					continue
				}
				return nil, &ATTError{
					ReqOpcode: rsp[1],
					Handle:    binary.LittleEndian.Uint16(rsp[2:4]),
					Code:      rsp[4],
				}
			}
			if expRsp != 0 && rsp[0] != expRsp {
				continue
			}
			return rsp, nil
		case <-timer.C:
			return nil, fmt.Errorf("ATT request 0x%02X timed out", req[0])
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-c.link.Closed():
			return nil, c.link.CloseErr()
		}
	}
}

func (c *GATTClient) roundTrip(ctx context.Context, req []byte) ([]byte, error) {
	rsp, err := c.roundTripOnce(ctx, req)
	var attErr *ATTError
	if errors.As(err, &attErr) && attErr.NeedsAuth() && c.smp != nil {
		c.authMu.Lock()
		authErr := c.smp.EnsureEncrypted(ctx)
		c.authMu.Unlock()
		if authErr != nil {
			return nil, authErr
		}
		return c.roundTripOnce(ctx, req)
	}
	return rsp, err
}

func (c *GATTClient) ExchangeMTU(ctx context.Context, desired uint16) (int, error) {
	if desired < 23 {
		desired = 23
	}
	req := make([]byte, 3)
	req[0] = attExchangeMTUReq
	binary.LittleEndian.PutUint16(req[1:3], desired)
	rsp, err := c.roundTripOnce(ctx, req)
	if err != nil {
		return c.MTU(), err
	}
	if len(rsp) >= 3 && rsp[0] == attExchangeMTURsp {
		serverMTU := int(binary.LittleEndian.Uint16(rsp[1:3]))
		if serverMTU < 23 {
			serverMTU = 23
		}
		negotiated := serverMTU
		if int(desired) < serverMTU {
			negotiated = int(desired)
		}
		c.mtuMu.Lock()
		c.mtu = negotiated
		c.mtuMu.Unlock()
	}
	return c.MTU(), nil
}

func (c *GATTClient) DiscoverAllPrimaryServices(ctx context.Context) ([]GATTService, error) {
	var services []GATTService
	start := uint16(0x0001)
	for start != 0 && start <= 0xFFFF {
		req := make([]byte, 7)
		req[0] = attReadByGroupTypeReq
		binary.LittleEndian.PutUint16(req[1:3], start)
		binary.LittleEndian.PutUint16(req[3:5], 0xFFFF)
		binary.LittleEndian.PutUint16(req[5:7], UUIDPrimaryService.Short16())

		rsp, err := c.roundTrip(ctx, req)
		var attErr *ATTError
		if errors.As(err, &attErr) && attErr.Code == attErrAttributeNotFound {
			break
		}
		if err != nil {
			return services, err
		}
		if len(rsp) < 2 || rsp[0] != attReadByGroupTypeRsp {
			return services, fmt.Errorf("unexpected ReadByGroupType response: %x", rsp)
		}
		elemLen := int(rsp[1])
		if elemLen != 6 && elemLen != 20 {
			return services, fmt.Errorf("unsupported service attribute length %d", elemLen)
		}
		var lastEnd uint16
		for off := 2; off+elemLen <= len(rsp); off += elemLen {
			sh := binary.LittleEndian.Uint16(rsp[off : off+2])
			eh := binary.LittleEndian.Uint16(rsp[off+2 : off+4])
			u, err := UUIDFromLE(rsp[off+4 : off+elemLen])
			if err != nil {
				return services, err
			}
			services = append(services, GATTService{
				UUID:        u,
				StartHandle: sh,
				EndHandle:   eh,
			})
			lastEnd = eh
		}
		if lastEnd == 0xFFFF || lastEnd < start {
			break
		}
		start = lastEnd + 1
	}
	return services, nil
}

func (c *GATTClient) DiscoverCharacteristics(ctx context.Context, startHandle, endHandle uint16) ([]GATTCharacteristic, error) {
	var chars []GATTCharacteristic
	start := startHandle
	for start <= endHandle && start != 0 {
		req := make([]byte, 7)
		req[0] = attReadByTypeReq
		binary.LittleEndian.PutUint16(req[1:3], start)
		binary.LittleEndian.PutUint16(req[3:5], endHandle)
		binary.LittleEndian.PutUint16(req[5:7], UUIDCharacteristic.Short16())

		rsp, err := c.roundTrip(ctx, req)
		var attErr *ATTError
		if errors.As(err, &attErr) && attErr.Code == attErrAttributeNotFound {
			break
		}
		if err != nil {
			return chars, err
		}
		if len(rsp) < 2 || rsp[0] != attReadByTypeRsp {
			return chars, fmt.Errorf("unexpected ReadByType response: %x", rsp)
		}
		elemLen := int(rsp[1])
		if elemLen != 7 && elemLen != 21 {
			return chars, fmt.Errorf("unsupported characteristic decl length %d", elemLen)
		}
		var lastDecl uint16
		for off := 2; off+elemLen <= len(rsp); off += elemLen {
			declHandle := binary.LittleEndian.Uint16(rsp[off : off+2])
			props := rsp[off+2]
			valHandle := binary.LittleEndian.Uint16(rsp[off+3 : off+5])
			u, err := UUIDFromLE(rsp[off+5 : off+elemLen])
			if err != nil {
				return chars, err
			}
			chars = append(chars, GATTCharacteristic{
				UUID:        u,
				DeclHandle:  declHandle,
				ValueHandle: valHandle,
				Properties:  props,
			})
			lastDecl = declHandle
		}
		if lastDecl >= endHandle || lastDecl < start {
			break
		}
		start = lastDecl + 1
	}
	return chars, nil
}

func (c *GATTClient) DiscoverDescriptors(ctx context.Context, startHandle, endHandle uint16) ([]GATTDescriptor, error) {
	if startHandle > endHandle || startHandle == 0 {
		return nil, nil
	}
	var descs []GATTDescriptor
	start := startHandle
	for start <= endHandle && start != 0 {
		req := make([]byte, 5)
		req[0] = attFindInformationReq
		binary.LittleEndian.PutUint16(req[1:3], start)
		binary.LittleEndian.PutUint16(req[3:5], endHandle)

		rsp, err := c.roundTrip(ctx, req)
		var attErr *ATTError
		if errors.As(err, &attErr) && attErr.Code == attErrAttributeNotFound {
			break
		}
		if err != nil {
			return descs, err
		}
		if len(rsp) < 2 || rsp[0] != attFindInformationRsp {
			return descs, fmt.Errorf("unexpected FindInformation response: %x", rsp)
		}
		format := rsp[1]
		elemLen := 4
		if format == 2 {
			elemLen = 18
		} else if format != 1 {
			return descs, fmt.Errorf("unsupported FindInformation format %d", format)
		}
		var lastHandle uint16
		for off := 2; off+elemLen <= len(rsp); off += elemLen {
			h := binary.LittleEndian.Uint16(rsp[off : off+2])
			u, err := UUIDFromLE(rsp[off+2 : off+elemLen])
			if err != nil {
				return descs, err
			}
			descs = append(descs, GATTDescriptor{UUID: u, Handle: h})
			lastHandle = h
		}
		if lastHandle >= endHandle || lastHandle < start {
			break
		}
		start = lastHandle + 1
	}
	return descs, nil
}

// DiscoverServiceTree discovers all services, their characteristics, and descriptors in one pass.
func (c *GATTClient) DiscoverServiceTree(ctx context.Context) ([]GATTService, error) {
	services, err := c.DiscoverAllPrimaryServices(ctx)
	if err != nil {
		return nil, err
	}
	for i := range services {
		chars, err := c.DiscoverCharacteristics(ctx, services[i].StartHandle, services[i].EndHandle)
		if err != nil {
			return nil, err
		}
		for j := range chars {
			descStart := chars[j].ValueHandle + 1
			descEnd := services[i].EndHandle
			if j+1 < len(chars) {
				descEnd = chars[j+1].DeclHandle - 1
			}
			if descStart <= descEnd {
				descs, err := c.DiscoverDescriptors(ctx, descStart, descEnd)
				if err == nil {
					chars[j].Descriptors = descs
				}
			}
		}
		services[i].Chars = chars
	}
	return services, nil
}

// ReadValue reads an attribute value, automatically using Read Blob Request for values longer than MTU-1.
func (c *GATTClient) ReadValue(ctx context.Context, handle uint16) ([]byte, error) {
	req := make([]byte, 3)
	req[0] = attReadReq
	binary.LittleEndian.PutUint16(req[1:3], handle)
	rsp, err := c.roundTrip(ctx, req)
	if err != nil {
		return nil, err
	}
	if len(rsp) < 1 || rsp[0] != attReadRsp {
		return nil, fmt.Errorf("unexpected Read response: %x", rsp)
	}
	buf := append([]byte(nil), rsp[1:]...)
	mtu := c.MTU()
	for len(rsp)-1 == mtu-1 && len(buf) < 4096 {
		blobReq := make([]byte, 5)
		blobReq[0] = attReadBlobReq
		binary.LittleEndian.PutUint16(blobReq[1:3], handle)
		binary.LittleEndian.PutUint16(blobReq[3:5], uint16(len(buf)))
		rsp, err = c.roundTrip(ctx, blobReq)
		if err != nil {
			var attErr *ATTError
			if errors.As(err, &attErr) && attErr.Code == 0x0B { // Invalid Offset -> exact end
				break
			}
			return buf, err
		}
		if len(rsp) < 1 || rsp[0] != attReadBlobRsp {
			break
		}
		if len(rsp) == 1 {
			break
		}
		buf = append(buf, rsp[1:]...)
	}
	return buf, nil
}

func (c *GATTClient) WriteValue(ctx context.Context, handle uint16, value []byte, withResponse bool) error {
	req := make([]byte, 3+len(value))
	if withResponse {
		req[0] = attWriteReq
	} else {
		req[0] = attWriteCmd
	}
	binary.LittleEndian.PutUint16(req[1:3], handle)
	copy(req[3:], value)

	if !withResponse {
		return c.link.L2CAP().Send(cidATT, req)
	}
	rsp, err := c.roundTrip(ctx, req)
	if err != nil {
		return err
	}
	if len(rsp) < 1 || rsp[0] != attWriteRsp {
		return fmt.Errorf("unexpected Write response: %x", rsp)
	}
	return nil
}

func (c *GATTClient) Subscribe(ctx context.Context, valueHandle, cccdHandle uint16, cb func([]byte)) error {
	return c.SubscribeWithProps(ctx, valueHandle, cccdHandle, 0x10, cb)
}

func (c *GATTClient) SubscribeWithProps(ctx context.Context, valueHandle, cccdHandle uint16, props uint8, cb func([]byte)) error {
	c.subMu.Lock()
	c.subs[valueHandle] = cb
	c.subMu.Unlock()

	if cccdHandle != 0 {
		cccdVal := []byte{0x01, 0x00}
		if (props&0x10) == 0 && (props&0x20) != 0 {
			cccdVal = []byte{0x02, 0x00}
		}
		if err := c.WriteValue(ctx, cccdHandle, cccdVal, true); err != nil {
			// Some compatible BLE HID chips reject WriteRequest on CCCD or only accept WriteCommand.
			if cmdErr := c.WriteValue(ctx, cccdHandle, cccdVal, false); cmdErr != nil {
				c.subMu.Lock()
				delete(c.subs, valueHandle)
				c.subMu.Unlock()
				return err
			}
		}
	}
	return nil
}

const CurrentGATTCacheSchema = 2

// CachedDeviceGATT stores discovered GATT handles and HID descriptor per device address.
type CachedDeviceGATT struct {
	SchemaVersion int                 `json:"schema_version,omitempty"`
	DeviceName    string              `json:"device_name,omitempty"`
	Manufacturer  string              `json:"manufacturer,omitempty"`
	ModelNumber   string              `json:"model_number,omitempty"`
	FirmwareRev   string              `json:"firmware_rev,omitempty"`
	SoftwareRev   string              `json:"software_rev,omitempty"`
	HardwareRev   string              `json:"hardware_rev,omitempty"`
	PnPHex        string              `json:"pnp_hex,omitempty"`
	ReportMap     string              `json:"report_map,omitempty"`
	ReportRefs    map[uint16][2]uint8 `json:"report_refs,omitempty"`
	Services      []GATTService       `json:"services,omitempty"`
}

type GATTCache struct {
	path  string
	mu    sync.Mutex
	items map[string]CachedDeviceGATT
}

func NewGATTCache(path string) *GATTCache {
	gc := &GATTCache{
		path:  path,
		items: make(map[string]CachedDeviceGATT),
	}
	gc.load()
	return gc
}

func (gc *GATTCache) load() {
	if gc.path == "" {
		return
	}
	data, err := os.ReadFile(gc.path)
	if err != nil {
		return
	}
	var m map[string]CachedDeviceGATT
	if err := json.Unmarshal(data, &m); err == nil && m != nil {
		for k, v := range m {
			gc.items[normAddrStr(k)] = v
		}
	}
}

func (gc *GATTCache) Get(addr string) (CachedDeviceGATT, bool) {
	gc.mu.Lock()
	defer gc.mu.Unlock()
	v, ok := gc.items[normAddrStr(addr)]
	return v, ok
}

func (gc *GATTCache) Put(addr string, item CachedDeviceGATT) error {
	gc.mu.Lock()
	defer gc.mu.Unlock()
	gc.items[normAddrStr(addr)] = item
	if gc.path == "" {
		return nil
	}
	if err := os.MkdirAll(filepath.Dir(gc.path), 0o755); err != nil {
		return err
	}
	data, err := json.MarshalIndent(gc.items, "", "  ")
	if err != nil {
		return err
	}
	tmp := gc.path + ".tmp"
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, gc.path)
}

func (gc *GATTCache) Delete(addr string) error {
	gc.mu.Lock()
	defer gc.mu.Unlock()
	delete(gc.items, normAddrStr(addr))
	if gc.path == "" {
		return nil
	}
	data, err := json.MarshalIndent(gc.items, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(gc.path, data, 0o600)
}
