//go:build !linux

package daemon

import "time"

func defaultSystemSleepDuration() time.Duration {
	return 0
}
