package ble

import (
	"bufio"
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"strconv"
	"strings"
	"sync"
	"time"
)

// H4 packet types
const (
	h4Command uint8 = 0x01
	h4ACL     uint8 = 0x02
	h4SCO     uint8 = 0x03
	h4Event   uint8 = 0x04
)

// Address types
const (
	AddrPublic uint8 = 0x00
	AddrRandom uint8 = 0x01
)

// HCI command opcodes
const (
	ocReset                        uint16 = 0x0C03
	ocSetEventMask                 uint16 = 0x0C01
	ocReadBufferSize               uint16 = 0x1005
	ocReadBDAddr                   uint16 = 0x1009
	ocDisconnect                   uint16 = 0x0406
	ocLESetEventMask               uint16 = 0x2001
	ocLEReadBufferSize             uint16 = 0x2002
	ocLEReadLocalSupportedFeatures uint16 = 0x2003
	ocLESetScanParameters          uint16 = 0x200B
	ocLESetScanEnable              uint16 = 0x200C
	ocLECreateConnection           uint16 = 0x200D
	ocLECreateConnectionCancel     uint16 = 0x200E
	ocLEConnectionUpdate           uint16 = 0x2013
	ocLEStartEncryption            uint16 = 0x2019
	ocLELTKRequestReply            uint16 = 0x201A
	ocLELTKRequestNegReply         uint16 = 0x201B
)

// HCI event codes
const (
	evtDisconnectionComplete uint8 = 0x05
	evtEncryptionChange      uint8 = 0x08
	evtCommandComplete       uint8 = 0x0E
	evtCommandStatus         uint8 = 0x0F
	evtHardwareError         uint8 = 0x10
	evtNumCompletedPackets   uint8 = 0x13
	evtEncKeyRefreshComplete uint8 = 0x30
	evtLEMeta                uint8 = 0x3E
)

// LE Meta subevents
const (
	leSubConnComplete         uint8 = 0x01
	leSubAdvReport            uint8 = 0x02
	leSubConnUpdateComplete   uint8 = 0x03
	leSubLTKRequest           uint8 = 0x05
	leSubEnhancedConnComplete uint8 = 0x0A
	leSubExtAdvReport         uint8 = 0x0D
)

// Addr is a 6-byte Bluetooth device address stored in big-endian display order (MSB..LSB).
type Addr [6]byte

func ParseAddr(s string) (Addr, error) {
	var a Addr
	parts := strings.Split(strings.TrimSpace(s), ":")
	if len(parts) != 6 {
		return a, fmt.Errorf("invalid bluetooth address %q", s)
	}
	for i, p := range parts {
		v, err := strconv.ParseUint(p, 16, 8)
		if err != nil {
			return a, fmt.Errorf("invalid bluetooth address %q: %w", s, err)
		}
		a[i] = byte(v)
	}
	return a, nil
}

func AddrFromLE(le []byte) Addr {
	var a Addr
	if len(le) >= 6 {
		for i := 0; i < 6; i++ {
			a[i] = le[5-i]
		}
	}
	return a
}

func (a Addr) LEBytes() [6]byte {
	return [6]byte{a[5], a[4], a[3], a[2], a[1], a[0]}
}

func (a Addr) String() string {
	return fmt.Sprintf("%02X:%02X:%02X:%02X:%02X:%02X", a[0], a[1], a[2], a[3], a[4], a[5])
}

func (a Addr) IsZero() bool {
	return a == (Addr{})
}

func (a Addr) IsResolvablePrivate() bool {
	return (a[0] & 0xC0) == 0x40
}

// AdvReport represents a parsed BLE advertising report.
type AdvReport struct {
	Address     Addr     `json:"address"`
	AddressType uint8    `json:"address_type"`
	EventType   uint8    `json:"event_type"`
	RSSI        int8     `json:"rssi"`
	Name        string   `json:"name,omitempty"`
	Service16   []uint16 `json:"service_16,omitempty"`
	Service128  []UUID   `json:"service_128,omitempty"`
	RawData     []byte   `json:"-"`
}

type cmdResult struct {
	status uint8
	params []byte
}

type pendingConn struct {
	ch chan connEvent
}

type connEvent struct {
	handle   uint16
	role     uint8
	peerAddr Addr
	peerType uint8
	status   uint8
}

type l2capReassembly struct {
	buf       []byte
	expected  int
	inProcess bool
}

// HCIError represents a non-zero HCI status code.
type HCIError struct {
	Op     string
	Status uint8
}

func (e *HCIError) Error() string {
	return fmt.Sprintf("HCI %s failed with status 0x%02X (%s)", e.Op, e.Status, hciErrorName(e.Status))
}

func hciErrorName(code uint8) string {
	switch code {
	case 0x00:
		return "Success"
	case 0x02:
		return "Unknown Connection Identifier"
	case 0x05:
		return "Authentication Failure"
	case 0x06:
		return "PIN or Key Missing"
	case 0x08:
		return "Connection Timeout"
	case 0x0C:
		return "Command Disallowed"
	case 0x13:
		return "Remote User Terminated Connection"
	case 0x16:
		return "Connection Terminated by Local Host"
	case 0x22:
		return "LMP/LL Response Timeout"
	case 0x3D:
		return "Connection Terminated due to MIC Failure"
	case 0x3E:
		return "Connection Failed to be Established"
	default:
		return "HCI Error"
	}
}

// HCI manages the H4 transport, command flow control, ACL segmentation/reassembly, and LE links.
type HCI struct {
	transport Transport
	logf      func(string, ...any)

	writeMu sync.Mutex

	cmdMu     sync.Mutex
	cmdTokens chan struct{}
	pending   map[uint16]chan cmdResult

	aclMTU    int
	aclSem    chan struct{}
	aclSendMu sync.Mutex
	aclMu     sync.Mutex
	inFlight  map[uint16]int
	reasm     map[uint16]*l2capReassembly

	scanMu sync.RWMutex
	scanCb func(AdvReport)

	connMu   sync.Mutex
	waitConn *pendingConn
	links    map[uint16]*Link

	encMu   sync.Mutex
	encWait map[uint16]chan uint8

	infoMu    sync.RWMutex
	localAddr Addr
	leFeats   uint64

	OnLTKRequest func(handle uint16, rand [8]byte, ediv uint16)

	closeOnce sync.Once
	closedCh  chan struct{}
}

// Link represents an active BLE ACL connection.
type Link struct {
	Handle       uint16
	PeerAddr     Addr
	PeerAddrType uint8
	Role         uint8 // 0 = central
	Encrypted    bool

	hci   *HCI
	l2cap *L2CAP

	closeOnce sync.Once
	closedCh  chan struct{}
	closeErr  error
	errMu     sync.Mutex
}

func NewHCI(t Transport, logf func(string, ...any)) *HCI {
	if logf == nil {
		logf = func(string, ...any) {}
	}
	h := &HCI{
		transport: t,
		logf:      logf,
		cmdTokens: make(chan struct{}, 1),
		pending:   make(map[uint16]chan cmdResult),
		aclMTU:    27,
		inFlight:  make(map[uint16]int),
		reasm:     make(map[uint16]*l2capReassembly),
		links:     make(map[uint16]*Link),
		encWait:   make(map[uint16]chan uint8),
		closedCh:  make(chan struct{}),
	}
	h.cmdTokens <- struct{}{}
	h.setACLPool(27, 4)
	go h.readLoop()
	return h
}

func (h *HCI) setACLPool(mtu, count int) {
	if mtu < 27 {
		mtu = 27
	}
	if count < 1 {
		count = 1
	}
	h.aclMu.Lock()
	defer h.aclMu.Unlock()
	h.aclMTU = mtu
	sem := make(chan struct{}, count)
	for i := 0; i < count; i++ {
		sem <- struct{}{}
	}
	h.aclSem = sem
}

func (h *HCI) Close() error {
	var err error
	h.closeOnce.Do(func() {
		close(h.closedCh)
		err = h.transport.Close()
		h.connMu.Lock()
		for _, link := range h.links {
			link.markClosed(errors.New("HCI closed"))
		}
		h.links = make(map[uint16]*Link)
		h.connMu.Unlock()
	})
	return err
}

func (h *HCI) Closed() <-chan struct{} {
	return h.closedCh
}

func (h *HCI) LocalAddr() Addr {
	h.infoMu.RLock()
	addr := h.localAddr
	h.infoMu.RUnlock()
	return addr
}

func (h *HCI) dropLink(handle uint16, cause error) {
	h.aclMu.Lock()
	inflight := h.inFlight[handle]
	delete(h.inFlight, handle)
	delete(h.reasm, handle)
	sem := h.aclSem
	for i := 0; i < inflight; i++ {
		select {
		case sem <- struct{}{}:
		default:
		}
	}
	h.aclMu.Unlock()

	h.connMu.Lock()
	link := h.links[handle]
	delete(h.links, handle)
	h.connMu.Unlock()
	if link != nil {
		link.markClosed(cause)
	}

	h.encMu.Lock()
	if ch, ok := h.encWait[handle]; ok {
		delete(h.encWait, handle)
		close(ch)
	}
	h.encMu.Unlock()
}

func (h *HCI) resetHostLinks(cause error) {
	h.connMu.Lock()
	stale := make([]*Link, 0, len(h.links))
	for _, link := range h.links {
		stale = append(stale, link)
	}
	h.links = make(map[uint16]*Link)
	h.connMu.Unlock()
	for _, link := range stale {
		link.markClosed(cause)
	}

	h.aclMu.Lock()
	h.inFlight = make(map[uint16]int)
	h.reasm = make(map[uint16]*l2capReassembly)
	h.aclMu.Unlock()

	h.encMu.Lock()
	for handle, ch := range h.encWait {
		delete(h.encWait, handle)
		close(ch)
	}
	h.encMu.Unlock()
}

func (h *HCI) GetLink(handle uint16) *Link {
	h.connMu.Lock()
	link := h.links[handle]
	h.connMu.Unlock()
	return link
}

func (h *HCI) Init(ctx context.Context) error {
	if _, err := h.sendCmd(ctx, ocReset, nil); err != nil {
		return err
	}
	h.resetHostLinks(errors.New("HCI controller reset"))
	// Allow controller brief time to settle after HCI Reset.
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-time.After(80 * time.Millisecond):
	}

	// Set Event Mask (enable standard + LE Meta Event bit 61)
	evtMask := []byte{0xFF, 0xFF, 0xFB, 0xFF, 0x07, 0xF8, 0xBF, 0x3D}
	if _, err := h.sendCmd(ctx, ocSetEventMask, evtMask); err != nil {
		h.logf("[HCI] SetEventMask warning: %v", err)
	}
	leMask := []byte{0xFF, 0x07, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00}
	if _, err := h.sendCmd(ctx, ocLESetEventMask, leMask); err != nil {
		h.logf("[HCI] LESetEventMask warning: %v", err)
	}

	var localAddr Addr
	if res, err := h.sendCmd(ctx, ocReadBDAddr, nil); err == nil && len(res.params) >= 7 {
		localAddr = AddrFromLE(res.params[1:7])
		h.infoMu.Lock()
		h.localAddr = localAddr
		h.infoMu.Unlock()
	} else {
		localAddr = h.LocalAddr()
	}

	brMTU, brCount := 0, 0
	if res, err := h.sendCmd(ctx, ocReadBufferSize, nil); err == nil && len(res.params) >= 8 {
		brMTU = int(binary.LittleEndian.Uint16(res.params[1:3]))
		brCount = int(binary.LittleEndian.Uint16(res.params[4:6]))
	}
	leMTU, leCount := 0, 0
	if res, err := h.sendCmd(ctx, ocLEReadBufferSize, nil); err == nil && len(res.params) >= 4 {
		leMTU = int(binary.LittleEndian.Uint16(res.params[1:3]))
		leCount = int(res.params[3])
	}
	if leMTU > 0 && leCount > 0 {
		h.setACLPool(leMTU, leCount)
	} else if brMTU > 0 && brCount > 0 {
		h.setACLPool(brMTU, brCount)
	}

	if res, err := h.sendCmd(ctx, ocLEReadLocalSupportedFeatures, nil); err == nil && len(res.params) >= 9 {
		feats := binary.LittleEndian.Uint64(res.params[1:9])
		h.infoMu.Lock()
		h.leFeats = feats
		h.infoMu.Unlock()
	}

	h.aclMu.Lock()
	mtu := h.aclMTU
	h.aclMu.Unlock()
	h.logf("[HCI] Initialized addr=%s aclMTU=%d", localAddr.String(), mtu)
	return nil
}

func (h *HCI) sendCmd(ctx context.Context, opcode uint16, params []byte) (cmdResult, error) {
	select {
	case <-h.cmdTokens:
	case <-ctx.Done():
		return cmdResult{}, ctx.Err()
	case <-h.closedCh:
		return cmdResult{}, errors.New("HCI closed")
	}

	ch := make(chan cmdResult, 1)
	h.cmdMu.Lock()
	h.pending[opcode] = ch
	h.cmdMu.Unlock()

	pkt := make([]byte, 4+len(params))
	pkt[0] = h4Command
	binary.LittleEndian.PutUint16(pkt[1:3], opcode)
	pkt[3] = byte(len(params))
	copy(pkt[4:], params)

	if err := h.writePacket(pkt); err != nil {
		h.cmdMu.Lock()
		delete(h.pending, opcode)
		h.cmdMu.Unlock()
		h.returnCmdToken(1)
		return cmdResult{}, err
	}

	select {
	case res := <-ch:
		if res.status != 0 {
			return res, &HCIError{Op: fmt.Sprintf("0x%04X", opcode), Status: res.status}
		}
		return res, nil
	case <-ctx.Done():
		h.cmdMu.Lock()
		delete(h.pending, opcode)
		h.cmdMu.Unlock()
		h.returnCmdToken(1)
		return cmdResult{}, ctx.Err()
	case <-h.closedCh:
		return cmdResult{}, errors.New("HCI closed")
	}
}

func (h *HCI) returnCmdToken(n int) {
	if n <= 0 {
		n = 1
	}
	for i := 0; i < n; i++ {
		select {
		case h.cmdTokens <- struct{}{}:
		default:
			return
		}
	}
}

func (h *HCI) writePacket(pkt []byte) error {
	h.writeMu.Lock()
	defer h.writeMu.Unlock()
	written := 0
	for written < len(pkt) {
		n, err := h.transport.Write(pkt[written:])
		if n > 0 {
			written += n
		}
		if err != nil {
			return err
		}
		if n == 0 {
			return io.ErrShortWrite
		}
	}
	return nil
}

func (h *HCI) sendACL(handle uint16, linkClosed <-chan struct{}, pdu []byte) error {
	h.aclSendMu.Lock()
	defer h.aclSendMu.Unlock()

	h.aclMu.Lock()
	mtu := h.aclMTU
	sem := h.aclSem
	h.aclMu.Unlock()
	if mtu < 27 {
		mtu = 27
	}

	for off := 0; off < len(pdu); off += mtu {
		end := off + mtu
		if end > len(pdu) {
			end = len(pdu)
		}
		chunk := pdu[off:end]
		// Core Spec: For LE-U ACL, PB=00 is First non-auto-flushable (Host -> Controller), PB=01 is Continuing.
		pb := uint16(0x00)
		if off > 0 {
			pb = 0x01
		}

		select {
		case <-sem:
		case <-linkClosed:
			return errors.New("link closed")
		case <-h.closedCh:
			return errors.New("HCI closed")
		}

		pkt := make([]byte, 5+len(chunk))
		pkt[0] = h4ACL
		binary.LittleEndian.PutUint16(pkt[1:3], (handle&0x0FFF)|(pb<<12))
		binary.LittleEndian.PutUint16(pkt[3:5], uint16(len(chunk)))
		copy(pkt[5:], chunk)

		h.aclMu.Lock()
		h.inFlight[handle]++
		h.aclMu.Unlock()

		if err := h.writePacket(pkt); err != nil {
			h.aclMu.Lock()
			if h.inFlight[handle] > 0 {
				h.inFlight[handle]--
			}
			h.aclMu.Unlock()
			select {
			case sem <- struct{}{}:
			default:
			}
			return err
		}
	}
	return nil
}

func (h *HCI) Scan(ctx context.Context, cb func(AdvReport)) error {
	h.scanMu.Lock()
	h.scanCb = cb
	h.scanMu.Unlock()
	defer func() {
		h.scanMu.Lock()
		h.scanCb = nil
		h.scanMu.Unlock()
		stopCtx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		_, _ = h.sendCmd(stopCtx, ocLESetScanEnable, []byte{0x00, 0x00})
		cancel()
	}()

	// Active scan: interval 60ms (0x0060), window 30ms (0x0030), public addr, accept all
	params := make([]byte, 7)
	params[0] = 0x01 // Active
	binary.LittleEndian.PutUint16(params[1:3], 0x0060)
	binary.LittleEndian.PutUint16(params[3:5], 0x0030)
	params[5] = AddrPublic
	params[6] = 0x00
	if _, err := h.sendCmd(ctx, ocLESetScanParameters, params); err != nil {
		return err
	}
	if _, err := h.sendCmd(ctx, ocLESetScanEnable, []byte{0x01, 0x00}); err != nil {
		return err
	}

	select {
	case <-ctx.Done():
		return nil
	case <-h.closedCh:
		return errors.New("HCI closed")
	}
}

func (h *HCI) Connect(ctx context.Context, peer Addr, peerType uint8) (*Link, error) {
	return h.connect(ctx, peer, peerType, 48) // 30 ms per 60 ms
}

// ConnectLowDuty narrows only the search window. The established link keeps
// the same timing for voice and key events as a normal connection.
func (h *HCI) ConnectLowDuty(ctx context.Context, peer Addr, peerType uint8) (*Link, error) {
	return h.connect(ctx, peer, peerType, 24) // 15 ms per 60 ms
}

func (h *HCI) connect(ctx context.Context, peer Addr, peerType uint8, window uint16) (*Link, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	waiter := &pendingConn{ch: make(chan connEvent, 1)}
	h.connMu.Lock()
	if h.waitConn != nil {
		h.connMu.Unlock()
		return nil, errors.New("another LE connection attempt is already in progress")
	}
	h.waitConn = waiter
	h.connMu.Unlock()

	defer func() {
		h.connMu.Lock()
		if h.waitConn == waiter {
			h.waitConn = nil
		}
		h.connMu.Unlock()
	}()

	params := make([]byte, 25)
	binary.LittleEndian.PutUint16(params[0:2], 0x0060) // scan interval 60ms
	binary.LittleEndian.PutUint16(params[2:4], window) // 0.625 ms units
	params[4] = 0x00                                   // initiator filter policy: peer addr
	params[5] = peerType
	le := peer.LEBytes()
	copy(params[6:12], le[:])
	params[12] = AddrPublic                           // own addr type
	binary.LittleEndian.PutUint16(params[13:15], 6)   // conn interval min 7.5ms (prevents 16ms ADPCM TX buffer overrun)
	binary.LittleEndian.PutUint16(params[15:17], 12)  // conn interval max 15ms
	binary.LittleEndian.PutUint16(params[17:19], 0)   // latency 0 (no slave sleep skipping)
	binary.LittleEndian.PutUint16(params[19:21], 500) // supervision timeout 5s
	binary.LittleEndian.PutUint16(params[21:23], 0)   // min CE
	binary.LittleEndian.PutUint16(params[23:25], 0)   // max CE

	// A suspend can race the command acknowledgement. In either case
	// explicitly stop the controller before releasing the connection slot.
	cancelAttempt := func() {
		cancelCtx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		_, _ = h.sendCmd(cancelCtx, ocLECreateConnectionCancel, nil)
	}
	if _, err := h.sendCmd(ctx, ocLECreateConnection, params); err != nil {
		if ctx.Err() != nil {
			cancelAttempt()
		}
		return nil, err
	}

	select {
	case ev := <-waiter.ch:
		if ev.status != 0 {
			return nil, &HCIError{Op: "LE_Connection_Complete", Status: ev.status}
		}
		h.connMu.Lock()
		link := h.links[ev.handle]
		h.connMu.Unlock()
		if link == nil {
			return nil, errors.New("connection completed but link disappeared")
		}
		return link, nil
	case <-ctx.Done():
		cancelAttempt()
		return nil, ctx.Err()
	case <-h.closedCh:
		return nil, errors.New("HCI closed")
	}
}

func (h *HCI) Disconnect(ctx context.Context, handle uint16, reason uint8) error {
	params := make([]byte, 3)
	binary.LittleEndian.PutUint16(params[0:2], handle)
	params[2] = reason
	_, err := h.sendCmd(ctx, ocDisconnect, params)
	var hciErr *HCIError
	if errors.As(err, &hciErr) && (hciErr.Status == 0x02 || hciErr.Status == 0x0C) {
		// Controller already dropped this connection (e.g. reset during sleep); evict stale host link immediately.
		h.dropLink(handle, fmt.Errorf("disconnected (stale handle 0x%04X: %s)", handle, hciErrorName(hciErr.Status)))
	}
	return err
}

func (h *HCI) UpdateConnParams(ctx context.Context, handle, minInt, maxInt, latency, timeout uint16) error {
	params := make([]byte, 14)
	binary.LittleEndian.PutUint16(params[0:2], handle)
	binary.LittleEndian.PutUint16(params[2:4], minInt)
	binary.LittleEndian.PutUint16(params[4:6], maxInt)
	binary.LittleEndian.PutUint16(params[6:8], latency)
	binary.LittleEndian.PutUint16(params[8:10], timeout)
	binary.LittleEndian.PutUint16(params[10:12], 0)
	binary.LittleEndian.PutUint16(params[12:14], 0)
	_, err := h.sendCmd(ctx, ocLEConnectionUpdate, params)
	return err
}

// StartEncryption issues HCI_LE_Start_Encryption. ltk is big-endian 16 bytes; rand is big-endian 8 bytes.
func (h *HCI) StartEncryption(ctx context.Context, handle uint16, rand [8]byte, ediv uint16, ltk [16]byte) error {
	waitCh := make(chan uint8, 1)
	h.encMu.Lock()
	h.encWait[handle] = waitCh
	h.encMu.Unlock()
	defer func() {
		h.encMu.Lock()
		if h.encWait[handle] == waitCh {
			delete(h.encWait, handle)
		}
		h.encMu.Unlock()
	}()

	params := make([]byte, 28)
	binary.LittleEndian.PutUint16(params[0:2], handle)
	randLE := reverseBytes(rand[:])
	copy(params[2:10], randLE)
	binary.LittleEndian.PutUint16(params[10:12], ediv)
	ltkLE := reverseBytes(ltk[:])
	copy(params[12:28], ltkLE)

	if _, err := h.sendCmd(ctx, ocLEStartEncryption, params); err != nil {
		return err
	}

	select {
	case status, ok := <-waitCh:
		if !ok {
			if link := h.GetLink(handle); link != nil && link.CloseErr() != nil {
				return link.CloseErr()
			}
			return errors.New("link disconnected during encryption")
		}
		if status != 0 {
			return &HCIError{Op: "LE_Start_Encryption", Status: status}
		}
		return nil
	case <-ctx.Done():
		return ctx.Err()
	case <-h.closedCh:
		return errors.New("HCI closed")
	}
}

func (h *HCI) ReplyLTK(ctx context.Context, handle uint16, ltk [16]byte) error {
	params := make([]byte, 18)
	binary.LittleEndian.PutUint16(params[0:2], handle)
	ltkLE := reverseBytes(ltk[:])
	copy(params[2:18], ltkLE)
	_, err := h.sendCmd(ctx, ocLELTKRequestReply, params)
	return err
}

func (h *HCI) ReplyLTKNegative(ctx context.Context, handle uint16) error {
	params := make([]byte, 2)
	binary.LittleEndian.PutUint16(params[0:2], handle)
	_, err := h.sendCmd(ctx, ocLELTKRequestNegReply, params)
	return err
}

func (h *HCI) readLoop() {
	br := bufio.NewReaderSize(h.transport, 4096)
	for {
		pktType, err := br.ReadByte()
		if err != nil {
			if !isClosedErr(err) {
				h.logf("[HCI] read error: %v", err)
			}
			_ = h.Close()
			return
		}
		switch pktType {
		case h4Event:
			hdr := make([]byte, 2)
			if _, err := io.ReadFull(br, hdr); err != nil {
				_ = h.Close()
				return
			}
			payload := make([]byte, hdr[1])
			if _, err := io.ReadFull(br, payload); err != nil {
				_ = h.Close()
				return
			}
			h.handleEvent(hdr[0], payload)
		case h4ACL:
			hdr := make([]byte, 4)
			if _, err := io.ReadFull(br, hdr); err != nil {
				_ = h.Close()
				return
			}
			handleFlags := binary.LittleEndian.Uint16(hdr[0:2])
			dlen := binary.LittleEndian.Uint16(hdr[2:4])
			payload := make([]byte, dlen)
			if _, err := io.ReadFull(br, payload); err != nil {
				_ = h.Close()
				return
			}
			h.handleACL(handleFlags&0x0FFF, uint8((handleFlags>>12)&0x03), payload)
		case h4SCO:
			hdr := make([]byte, 3)
			if _, err := io.ReadFull(br, hdr); err != nil {
				_ = h.Close()
				return
			}
			discard := make([]byte, hdr[2])
			if _, err := io.ReadFull(br, discard); err != nil {
				_ = h.Close()
				return
			}
		default:
			// Ignore out-of-sync byte during chip wakeup.
		}
	}
}

func (h *HCI) handleEvent(code uint8, params []byte) {
	switch code {
	case evtCommandComplete:
		if len(params) < 3 {
			return
		}
		numPkts := int(params[0])
		opcode := binary.LittleEndian.Uint16(params[1:3])
		rest := append([]byte(nil), params[3:]...)
		status := uint8(0)
		if len(rest) > 0 {
			status = rest[0]
		}
		h.completeCmd(opcode, cmdResult{status: status, params: rest}, numPkts)

	case evtCommandStatus:
		if len(params) < 4 {
			return
		}
		status := params[0]
		numPkts := int(params[1])
		opcode := binary.LittleEndian.Uint16(params[2:4])
		h.completeCmd(opcode, cmdResult{status: status, params: params}, numPkts)

	case evtNumCompletedPackets:
		if len(params) < 1 {
			return
		}
		n := int(params[0])
		if len(params) < 1+n*4 {
			return
		}
		h.aclMu.Lock()
		sem := h.aclSem
		for i := 0; i < n; i++ {
			off := 1 + i*4
			handle := binary.LittleEndian.Uint16(params[off : off+2])
			done := int(binary.LittleEndian.Uint16(params[off+2 : off+4]))
			if h.inFlight[handle] >= done {
				h.inFlight[handle] -= done
			} else {
				h.inFlight[handle] = 0
			}
			for j := 0; j < done; j++ {
				select {
				case sem <- struct{}{}:
				default:
				}
			}
		}
		h.aclMu.Unlock()

	case evtDisconnectionComplete:
		if len(params) < 4 {
			return
		}
		status := params[0]
		handle := binary.LittleEndian.Uint16(params[1:3])
		reason := params[3]
		if status != 0 {
			return
		}
		h.dropLink(handle, fmt.Errorf("disconnected (reason 0x%02X: %s)", reason, hciErrorName(reason)))

	case evtEncryptionChange:
		if len(params) < 4 {
			return
		}
		status := params[0]
		handle := binary.LittleEndian.Uint16(params[1:3])
		encEnabled := params[3] != 0
		h.connMu.Lock()
		if link, ok := h.links[handle]; ok {
			link.Encrypted = status == 0 && encEnabled
		}
		h.connMu.Unlock()
		h.encMu.Lock()
		if ch, ok := h.encWait[handle]; ok {
			select {
			case ch <- status:
			default:
			}
			delete(h.encWait, handle)
		}
		h.encMu.Unlock()

	case evtEncKeyRefreshComplete:
		if len(params) < 3 {
			return
		}
		status := params[0]
		handle := binary.LittleEndian.Uint16(params[1:3])
		h.connMu.Lock()
		if link, ok := h.links[handle]; ok && status == 0 {
			link.Encrypted = true
		}
		h.connMu.Unlock()
		h.encMu.Lock()
		if ch, ok := h.encWait[handle]; ok {
			select {
			case ch <- status:
			default:
			}
			delete(h.encWait, handle)
		}
		h.encMu.Unlock()

	case evtHardwareError:
		if len(params) >= 1 {
			h.logf("[HCI] hardware error event: 0x%02X", params[0])
		}

	case evtLEMeta:
		if len(params) < 1 {
			return
		}
		h.handleLEMeta(params[0], params[1:])
	}
}

func (h *HCI) completeCmd(opcode uint16, res cmdResult, numPkts int) {
	h.cmdMu.Lock()
	ch := h.pending[opcode]
	if ch != nil {
		delete(h.pending, opcode)
	}
	shouldReturn := ch != nil || len(h.pending) == 0
	h.cmdMu.Unlock()
	if shouldReturn {
		h.returnCmdToken(numPkts)
	}
	if ch != nil {
		select {
		case ch <- res:
		default:
		}
	}
}

func (h *HCI) handleLEMeta(sub uint8, params []byte) {
	switch sub {
	case leSubConnComplete:
		if len(params) < 18 {
			return
		}
		ev := connEvent{
			status:   params[0],
			handle:   binary.LittleEndian.Uint16(params[1:3]),
			role:     params[3],
			peerType: params[4],
			peerAddr: AddrFromLE(params[5:11]),
		}
		if ev.status == 0 {
			iv := binary.LittleEndian.Uint16(params[11:13])
			lat := binary.LittleEndian.Uint16(params[13:15])
			sup := binary.LittleEndian.Uint16(params[15:17])
			h.logf("[HCI] ConnComplete handle=0x%04X interval=%.2fms latency=%d timeout=%dms",
				ev.handle, float64(iv)*1.25, lat, int(sup)*10)
		}
		h.finishConnEvent(ev)

	case leSubConnUpdateComplete:
		if len(params) >= 9 && params[0] == 0 {
			handle := binary.LittleEndian.Uint16(params[1:3])
			iv := binary.LittleEndian.Uint16(params[3:5])
			lat := binary.LittleEndian.Uint16(params[5:7])
			sup := binary.LittleEndian.Uint16(params[7:9])
			h.logf("[HCI] ConnUpdateComplete handle=0x%04X interval=%.2fms latency=%d timeout=%dms",
				handle, float64(iv)*1.25, lat, int(sup)*10)
		}

	case leSubEnhancedConnComplete:
		if len(params) < 30 {
			return
		}
		ev := connEvent{
			status:   params[0],
			handle:   binary.LittleEndian.Uint16(params[1:3]),
			role:     params[3],
			peerType: params[4],
			peerAddr: AddrFromLE(params[5:11]),
		}
		if ev.status == 0 {
			iv := binary.LittleEndian.Uint16(params[23:25])
			lat := binary.LittleEndian.Uint16(params[25:27])
			sup := binary.LittleEndian.Uint16(params[27:29])
			h.logf("[HCI] EnhConnComplete handle=0x%04X interval=%.2fms latency=%d timeout=%dms",
				ev.handle, float64(iv)*1.25, lat, int(sup)*10)
		}
		h.finishConnEvent(ev)

	case leSubAdvReport:
		h.parseAdvReports(params)

	case leSubExtAdvReport:
		h.parseExtAdvReports(params)

	case leSubLTKRequest:
		if len(params) < 12 {
			return
		}
		handle := binary.LittleEndian.Uint16(params[0:2])
		var randBE [8]byte
		copy(randBE[:], reverseBytes(params[2:10]))
		ediv := binary.LittleEndian.Uint16(params[10:12])
		if h.OnLTKRequest != nil {
			go h.OnLTKRequest(handle, randBE, ediv)
		} else {
			go func() {
				ctx, cancel := context.WithTimeout(context.Background(), time.Second)
				_ = h.ReplyLTKNegative(ctx, handle)
				cancel()
			}()
		}
	}
}

func (h *HCI) finishConnEvent(ev connEvent) {
	if ev.status == 0 {
		link := &Link{
			Handle:       ev.handle,
			PeerAddr:     ev.peerAddr,
			PeerAddrType: ev.peerType,
			Role:         ev.role,
			hci:          h,
			closedCh:     make(chan struct{}),
		}
		link.l2cap = newL2CAP(link)
		h.connMu.Lock()
		h.links[ev.handle] = link
		w := h.waitConn
		h.connMu.Unlock()
		if w != nil {
			select {
			case w.ch <- ev:
			default:
			}
		}
		return
	}
	h.connMu.Lock()
	w := h.waitConn
	h.connMu.Unlock()
	if w != nil {
		select {
		case w.ch <- ev:
		default:
		}
	}
}

func (h *HCI) parseAdvReports(params []byte) {
	if len(params) < 1 {
		return
	}
	count := int(params[0])
	off := 1
	for i := 0; i < count; i++ {
		if off+9 > len(params) {
			return
		}
		evType := params[off]
		addrType := params[off+1]
		addr := AddrFromLE(params[off+2 : off+8])
		dataLen := int(params[off+8])
		off += 9
		if off+dataLen+1 > len(params) {
			return
		}
		adData := append([]byte(nil), params[off:off+dataLen]...)
		rssi := int8(params[off+dataLen])
		off += dataLen + 1

		rep := AdvReport{
			Address:     addr,
			AddressType: addrType,
			EventType:   evType,
			RSSI:        rssi,
			RawData:     adData,
		}
		parseADFields(&rep, adData)

		h.scanMu.RLock()
		cb := h.scanCb
		h.scanMu.RUnlock()
		if cb != nil {
			cb(rep)
		}
	}
}

func (h *HCI) parseExtAdvReports(params []byte) {
	if len(params) < 1 {
		return
	}
	count := int(params[0])
	off := 1
	for i := 0; i < count; i++ {
		if off+24 > len(params) {
			return
		}
		evType := uint8(binary.LittleEndian.Uint16(params[off : off+2]))
		addrType := params[off+2]
		addr := AddrFromLE(params[off+3 : off+9])
		rssi := int8(params[off+13])
		dataLen := int(params[off+23])
		off += 24
		if off+dataLen > len(params) {
			return
		}
		adData := append([]byte(nil), params[off:off+dataLen]...)
		off += dataLen

		rep := AdvReport{
			Address:     addr,
			AddressType: addrType,
			EventType:   evType,
			RSSI:        rssi,
			RawData:     adData,
		}
		parseADFields(&rep, adData)

		h.scanMu.RLock()
		cb := h.scanCb
		h.scanMu.RUnlock()
		if cb != nil {
			cb(rep)
		}
	}
}

func parseADFields(rep *AdvReport, data []byte) {
	for i := 0; i < len(data); {
		l := int(data[i])
		if l == 0 {
			break
		}
		if i+1+l > len(data) {
			break
		}
		adType := data[i+1]
		val := data[i+2 : i+1+l]
		switch adType {
		case 0x08, 0x09: // Shortened / Complete Local Name
			if rep.Name == "" || adType == 0x09 {
				rep.Name = strings.TrimRight(string(val), "\x00")
			}
		case 0x02, 0x03: // 16-bit Service UUIDs
			for j := 0; j+1 < len(val); j += 2 {
				rep.Service16 = append(rep.Service16, binary.LittleEndian.Uint16(val[j:j+2]))
			}
		case 0x06, 0x07: // 128-bit Service UUIDs
			for j := 0; j+15 < len(val); j += 16 {
				u, _ := UUIDFromLE(val[j : j+16])
				rep.Service128 = append(rep.Service128, u)
			}
		}
		i += 1 + l
	}
}

func (h *HCI) handleACL(handle uint16, pb uint8, payload []byte) {
	h.aclMu.Lock()
	r := h.reasm[handle]
	if r == nil {
		r = &l2capReassembly{}
		h.reasm[handle] = r
	}

	var completed []byte
	if pb == 0x02 || pb == 0x00 {
		if len(payload) < 4 {
			r.inProcess = false
			r.buf = nil
			h.aclMu.Unlock()
			return
		}
		l2capLen := int(binary.LittleEndian.Uint16(payload[0:2]))
		total := 4 + l2capLen
		if len(payload) == total {
			completed = append([]byte(nil), payload...)
			r.inProcess = false
			r.buf = nil
		} else if len(payload) < total {
			r.buf = append([]byte(nil), payload...)
			r.expected = total
			r.inProcess = true
		} else {
			completed = append([]byte(nil), payload[:total]...)
			r.inProcess = false
			r.buf = nil
		}
	} else if pb == 0x01 && r.inProcess {
		r.buf = append(r.buf, payload...)
		if len(r.buf) >= r.expected {
			completed = append([]byte(nil), r.buf[:r.expected]...)
			r.inProcess = false
			r.buf = nil
		}
	}
	h.aclMu.Unlock()

	if len(completed) < 4 {
		return
	}
	cid := binary.LittleEndian.Uint16(completed[2:4])
	sdu := completed[4:]

	h.connMu.Lock()
	link := h.links[handle]
	h.connMu.Unlock()
	if link != nil && link.l2cap != nil {
		link.l2cap.dispatch(cid, sdu)
	}
}

func (l *Link) SendL2CAP(cid uint16, sdu []byte) error {
	select {
	case <-l.closedCh:
		return l.CloseErr()
	default:
	}
	pdu := make([]byte, 4+len(sdu))
	binary.LittleEndian.PutUint16(pdu[0:2], uint16(len(sdu)))
	binary.LittleEndian.PutUint16(pdu[2:4], cid)
	copy(pdu[4:], sdu)
	return l.hci.sendACL(l.Handle, l.closedCh, pdu)
}

func (l *Link) L2CAP() *L2CAP {
	return l.l2cap
}

func (l *Link) IsEncrypted() bool {
	if l.hci == nil {
		return l.Encrypted
	}
	l.hci.connMu.Lock()
	enc := l.Encrypted
	l.hci.connMu.Unlock()
	return enc
}

func (l *Link) Closed() <-chan struct{} {
	return l.closedCh
}

func (l *Link) CloseErr() error {
	l.errMu.Lock()
	defer l.errMu.Unlock()
	return l.closeErr
}

func (l *Link) Disconnect(ctx context.Context) error {
	return l.hci.Disconnect(ctx, l.Handle, 0x13)
}

// ForceClose drops the host-side link immediately when the underlying controller
// stopped responding or already reset across system sleep.
func (l *Link) ForceClose(err error) {
	if err == nil {
		err = errors.New("link force-closed")
	}
	if l.hci != nil {
		l.hci.dropLink(l.Handle, err)
		return
	}
	l.markClosed(err)
}

func (l *Link) markClosed(err error) {
	l.closeOnce.Do(func() {
		l.errMu.Lock()
		l.closeErr = err
		l.errMu.Unlock()
		close(l.closedCh)
		if l.l2cap != nil {
			l.l2cap.close()
		}
	})
}

func reverseBytes(in []byte) []byte {
	out := make([]byte, len(in))
	for i := 0; i < len(in); i++ {
		out[i] = in[len(in)-1-i]
	}
	return out
}
