//go:build !linux

package mtk

import (
	"fmt"
	"io"
	"runtime"
)

func kernelRelease() string {
	return ""
}

func openDevice(path string) (io.ReadWriteCloser, error) {
	return nil, fmt.Errorf("MediaTek /dev/stpbt transport is only supported on Linux (current OS: %s)", runtime.GOOS)
}
