//go:build linux

package daemon

import (
	"syscall"
	"time"
	"unsafe"
)

const (
	linuxClockMonotonic = 1
	linuxClockBoottime  = 7
)

// defaultSystemSleepDuration returns total kernel suspend duration (CLOCK_BOOTTIME - CLOCK_MONOTONIC).
func defaultSystemSleepDuration() time.Duration {
	var mono, boot syscall.Timespec
	_, _, e1 := syscall.Syscall(syscall.SYS_CLOCK_GETTIME, linuxClockMonotonic, uintptr(unsafe.Pointer(&mono)), 0)
	_, _, e2 := syscall.Syscall(syscall.SYS_CLOCK_GETTIME, linuxClockBoottime, uintptr(unsafe.Pointer(&boot)), 0)
	if e1 != 0 || e2 != 0 {
		return 0
	}
	diff := time.Duration(boot.Nano() - mono.Nano())
	if diff < 0 {
		return 0
	}
	return diff
}
