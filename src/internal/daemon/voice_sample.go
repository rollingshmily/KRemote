package daemon

import (
	"errors"
	"io/fs"
	"os"
	"path/filepath"
)

// An explicitly installed, one-shot marker authorizes exactly one local copy
// of the ASR input for that gesture. Normal installs have neither marker.
func saveVoiceTestSample(dataDir string, handsFree bool, wav []byte) error {
	return saveVoiceTestSamplePair(dataDir, handsFree, nil, wav)
}

func saveVoiceTestSamplePair(dataDir string, handsFree bool, rawWAV, enhWAV []byte) error {
	name := "hold"
	if handsFree {
		name = "tap"
	}
	base := filepath.Join(dataDir, "voice-test", name)
	// Rename claims the marker even across two concurrently finishing sessions.
	if err := os.Rename(base+".armed", base+".pending"); err != nil {
		if errors.Is(err, fs.ErrNotExist) {
			return nil
		}
		return err
	}
	defer os.Remove(base + ".pending")
	if _, err := os.Stat(base + ".wav"); err == nil {
		return nil
	} else if !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	if len(rawWAV) > 0 {
		rawTmp := base + "_raw.pending"
		if err := os.WriteFile(rawTmp, rawWAV, 0600); err == nil {
			_ = os.Rename(rawTmp, base+"_raw.wav")
		} else {
			_ = os.Remove(rawTmp)
		}
	}
	if err := os.WriteFile(base+".pending", enhWAV, 0600); err != nil {
		return err
	}
	return os.Rename(base+".pending", base+".wav")
}
