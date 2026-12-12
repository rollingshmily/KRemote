package ble

import (
	"errors"
	"io"
	"net"
	"sync"
)

// Transport represents a raw HCI H4 packet byte stream (e.g. /dev/stpbt or an in-memory mock).
type Transport interface {
	io.ReadWriteCloser
}

// MemoryTransportPair creates two connected in-memory bidirectional transports for unit & integration tests.
func MemoryTransportPair() (Transport, Transport) {
	c1, c2 := net.Pipe()
	return &pipeTransport{Conn: c1}, &pipeTransport{Conn: c2}
}

type pipeTransport struct {
	net.Conn
	closeOnce sync.Once
}

func (p *pipeTransport) Close() error {
	var err error
	p.closeOnce.Do(func() {
		err = p.Conn.Close()
	})
	return err
}

func isClosedErr(err error) bool {
	return err == nil || errors.Is(err, io.EOF) || errors.Is(err, io.ErrClosedPipe) || errors.Is(err, net.ErrClosed)
}
