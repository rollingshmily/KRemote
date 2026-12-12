//go:build linux

package mtk

import (
	"errors"
	"fmt"
	"io"
	"sync"
	"syscall"
	"unsafe"
)

func kernelRelease() string {
	var uts syscall.Utsname
	if err := syscall.Uname(&uts); err != nil {
		return ""
	}
	buf := make([]byte, 0, len(uts.Release))
	for _, b := range uts.Release {
		if b == 0 {
			break
		}
		buf = append(buf, byte(b))
	}
	return string(buf)
}

const (
	pollIn  int16 = 0x0001
	pollErr int16 = 0x0008
	pollHup int16 = 0x0010
	pollNvl int16 = 0x0020
)

type pollFd struct {
	fd      int32
	events  int16
	revents int16
}

// stpbtTransport wraps /dev/stpbt with raw non-blocking FDs, a 4KB packet-aligned read buffer
// (matching MediaTek wmt_cdev_bt skb read semantics), and a self-pipe so Close() wakes blocked I/O immediately.
type stpbtTransport struct {
	devFd int
	wakeR int
	wakeW int

	rxMu    sync.Mutex
	rxBuf   [4096]byte
	rxStart int
	rxEnd   int

	closeOnce sync.Once
	closedMu  sync.RWMutex
	closed    bool
	ioWG      sync.WaitGroup
}

func openDevice(path string) (io.ReadWriteCloser, error) {
	devFd, err := syscall.Open(path, syscall.O_RDWR|syscall.O_NONBLOCK|syscall.O_CLOEXEC, 0)
	if err != nil {
		return nil, fmt.Errorf("open %s: %w", path, err)
	}

	var p [2]int
	if err := syscall.Pipe2(p[:], syscall.O_NONBLOCK|syscall.O_CLOEXEC); err != nil {
		_ = syscall.Close(devFd)
		return nil, fmt.Errorf("create wakeup pipe: %w", err)
	}

	return &stpbtTransport{
		devFd: devFd,
		wakeR: p[0],
		wakeW: p[1],
	}, nil
}

func (t *stpbtTransport) Read(p []byte) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	t.rxMu.Lock()
	defer t.rxMu.Unlock()

	if t.rxStart < t.rxEnd {
		n := copy(p, t.rxBuf[t.rxStart:t.rxEnd])
		t.rxStart += n
		return n, nil
	}

	t.closedMu.RLock()
	if t.closed {
		t.closedMu.RUnlock()
		return 0, io.EOF
	}
	t.ioWG.Add(1)
	devFd := t.devFd
	wakeFd := t.wakeR
	t.closedMu.RUnlock()
	defer t.ioWG.Done()

	emptyReads := 0
	for {
		t.closedMu.RLock()
		isClosed := t.closed
		t.closedMu.RUnlock()
		if isClosed {
			return 0, io.EOF
		}

		n, err := syscall.Read(devFd, t.rxBuf[:])
		if n > 0 {
			copied := copy(p, t.rxBuf[:n])
			t.rxStart = copied
			t.rxEnd = n
			return copied, nil
		}
		if err == nil && n == 0 {
			emptyReads++
			if emptyReads > 8 {
				return 0, io.EOF
			}
		} else if err != nil && !errors.Is(err, syscall.EAGAIN) && !errors.Is(err, syscall.EWOULDBLOCK) && !errors.Is(err, syscall.EINTR) {
			return 0, err
		}

		fds := [2]pollFd{
			{fd: int32(devFd), events: pollIn},
			{fd: int32(wakeFd), events: pollIn},
		}
		for {
			_, _, errno := syscall.Syscall(syscall.SYS_POLL, uintptr(unsafe.Pointer(&fds[0])), 2, ^uintptr(0))
			if errno == syscall.EINTR {
				continue
			}
			if errno != 0 {
				return 0, errno
			}
			break
		}

		if fds[1].revents != 0 {
			return 0, io.EOF
		}
		if fds[0].revents&(pollErr|pollHup|pollNvl) != 0 && fds[0].revents&pollIn == 0 {
			return 0, io.EOF
		}
	}
}

func (t *stpbtTransport) Write(p []byte) (int, error) {
	t.closedMu.RLock()
	if t.closed {
		t.closedMu.RUnlock()
		return 0, io.ErrClosedPipe
	}
	t.ioWG.Add(1)
	devFd := t.devFd
	wakeFd := t.wakeR
	t.closedMu.RUnlock()
	defer t.ioWG.Done()

	written := 0
	for written < len(p) {
		t.closedMu.RLock()
		isClosed := t.closed
		t.closedMu.RUnlock()
		if isClosed {
			return written, io.ErrClosedPipe
		}

		n, err := syscall.Write(devFd, p[written:])
		if n > 0 {
			written += n
		}
		if err != nil {
			if errors.Is(err, syscall.EINTR) {
				continue
			}
			if errors.Is(err, syscall.EAGAIN) || errors.Is(err, syscall.EWOULDBLOCK) {
				fds := [2]pollFd{
					{fd: int32(devFd), events: 0x0004 /* POLLOUT */},
					{fd: int32(wakeFd), events: pollIn},
				}
				_, _, errno := syscall.Syscall(syscall.SYS_POLL, uintptr(unsafe.Pointer(&fds[0])), 2, ^uintptr(0))
				if errno != 0 && errno != syscall.EINTR {
					return written, errno
				}
				if fds[1].revents != 0 {
					return written, io.ErrClosedPipe
				}
				continue
			}
			return written, err
		}
	}
	return written, nil
}

func (t *stpbtTransport) Close() error {
	var firstErr error
	t.closeOnce.Do(func() {
		t.closedMu.Lock()
		t.closed = true
		t.closedMu.Unlock()

		_, _ = syscall.Write(t.wakeW, []byte{1})
		t.ioWG.Wait()

		if err := syscall.Close(t.devFd); err != nil {
			firstErr = err
		}
		_ = syscall.Close(t.wakeW)
		_ = syscall.Close(t.wakeR)
	})
	return firstErr
}
