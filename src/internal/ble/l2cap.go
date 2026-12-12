package ble

import (
	"context"
	"encoding/binary"
	"sync"
	"time"
)

const (
	cidATT   uint16 = 0x0004
	cidLESig uint16 = 0x0005
	cidSMP   uint16 = 0x0006
)

const (
	l2capConnParamUpdateReq uint8 = 0x12
	l2capConnParamUpdateRsp uint8 = 0x13
)

// L2CAP routes fixed LE channels (ATT, LE Signaling, SMP) for a Link.
type L2CAP struct {
	link     *Link
	mu       sync.RWMutex
	handlers map[uint16]func([]byte)
}

func newL2CAP(link *Link) *L2CAP {
	l := &L2CAP{
		link:     link,
		handlers: make(map[uint16]func([]byte)),
	}
	l.Register(cidLESig, l.handleLESignaling)
	return l
}

func (l *L2CAP) Register(cid uint16, fn func([]byte)) {
	l.mu.Lock()
	l.handlers[cid] = fn
	l.mu.Unlock()
}

func (l *L2CAP) Send(cid uint16, payload []byte) error {
	return l.link.SendL2CAP(cid, payload)
}

func (l *L2CAP) dispatch(cid uint16, sdu []byte) {
	l.mu.RLock()
	fn := l.handlers[cid]
	l.mu.RUnlock()
	if fn != nil {
		fn(sdu)
	}
}

func (l *L2CAP) close() {
	l.mu.Lock()
	l.handlers = make(map[uint16]func([]byte))
	l.mu.Unlock()
}

func (l *L2CAP) handleLESignaling(sdu []byte) {
	if len(sdu) < 4 {
		return
	}
	code := sdu[0]
	ident := sdu[1]
	length := int(binary.LittleEndian.Uint16(sdu[2:4]))
	if len(sdu) < 4+length {
		return
	}
	data := sdu[4 : 4+length]
	if code != l2capConnParamUpdateReq || len(data) < 8 {
		return
	}

	minInt := binary.LittleEndian.Uint16(data[0:2])
	maxInt := binary.LittleEndian.Uint16(data[2:4])
	latency := binary.LittleEndian.Uint16(data[4:6])
	timeout := binary.LittleEndian.Uint16(data[6:8])

	if l.link != nil && l.link.hci != nil {
		l.link.hci.logf("[L2CAP] ConnParamUpdateReq: min=%.2fms max=%.2fms latency=%d timeout=%dms",
			float64(minInt)*1.25, float64(maxInt)*1.25, latency, int(timeout)*10)
	}

	// Keep interval <= 15ms (12 units) and latency == 0 so 16kHz ADPCM voice streaming (1 pkt / 16ms)
	// never suffers peripheral TX ring-buffer overruns when the physical voice button is released.
	if minInt > 12 || latency > 0 {
		rsp := make([]byte, 6)
		rsp[0] = l2capConnParamUpdateRsp
		rsp[1] = ident
		binary.LittleEndian.PutUint16(rsp[2:4], 2)
		binary.LittleEndian.PutUint16(rsp[4:6], 0x0001) // Rejected: preserve low-latency audio link
		_ = l.Send(cidLESig, rsp)
		if timeout > 500 && l.link != nil && l.link.hci != nil {
			go func() {
				ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
				defer cancel()
				_ = l.link.hci.UpdateConnParams(ctx, l.link.Handle, 6, 12, 0, timeout)
			}()
		}
		return
	}

	if maxInt > 12 {
		maxInt = 12
	}
	if minInt < 6 {
		minInt = 6
	}
	if timeout < 500 {
		timeout = 500
	}

	rsp := make([]byte, 6)
	rsp[0] = l2capConnParamUpdateRsp
	rsp[1] = ident
	binary.LittleEndian.PutUint16(rsp[2:4], 2)
	binary.LittleEndian.PutUint16(rsp[4:6], 0x0000) // Accepted
	_ = l.Send(cidLESig, rsp)

	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = l.link.hci.UpdateConnParams(ctx, l.link.Handle, minInt, maxInt, 0, timeout)
	}()
}
