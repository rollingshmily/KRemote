package g9n9n

import (
	"encoding/binary"
	"math"
	"os"
	"path/filepath"
	"testing"
)

func TestFFT512RoundTrip(t *testing.T) {
	var orig, re, im [512]float64
	for i := 0; i < 512; i++ {
		v := math.Sin(2*math.Pi*float64(i)*7.0/512.0) + 0.4*math.Cos(2*math.Pi*float64(i)*63.0/512.0)
		orig[i] = v
		re[i] = v
	}
	fft512(&re, &im, false)
	fft512(&re, &im, true)
	for i := 0; i < 512; i++ {
		if math.Abs(re[i]-orig[i]) > 1e-9 || math.Abs(im[i]) > 1e-9 {
			t.Fatalf("FFT round-trip mismatch at %d: got (%g, %gi), want %g", i, re[i], im[i], orig[i])
		}
	}
}

func TestEnhanceJieliVoicePCMRemovesDCClicksAndBoostsQuietTail(t *testing.T) {
	const sr = 16000
	n := 6 * sr
	raw := make([]int16, n)

	// Simulate 0x011B signature:
	// - +3250 * exp(-t/1.13s) startup DC drift (+4500 initial jump after 40 zero samples)
	// - ~250 RMS high-frequency ADC hiss
	// - isolated table-drop mechanical click at 0.58s (peak 18500)
	// - quiet far-field utterance: 2.0s..3.0s (amp 550) + trailing quiet phrase 3.2s..4.2s (amp 300)
	// - full-scale second-press mechanical pop in the last 60ms (+/-32767)
	for i := 40; i < n; i++ {
		tm := float64(i) / float64(sr)
		dc := 3250.0 * math.Exp(-tm/1.13)
		if i < 120 {
			dc = 4500.0
		}
		hiss := 240.0 * math.Sin(2*math.Pi*1880.0*tm) * math.Cos(2*math.Pi*310.0*tm)
		var sig float64
		switch {
		case i >= int(0.58*sr) && i < int(0.60*sr):
			sig = 18500.0 * math.Sin(2*math.Pi*1100.0*tm)
		case i >= 2*sr && i < 3*sr:
			sig = 620.0 * math.Sin(2*math.Pi*420.0*tm)
		case i >= int(3.2*sr) && i < int(4.2*sr):
			sig = 340.0 * math.Sin(2*math.Pi*380.0*tm)
		case i >= n-int(0.06*sr) && i < n-int(0.03*sr):
			if (i/6)%2 == 0 {
				sig = 32767
			} else {
				sig = -32768
			}
		}
		v := int(math.Round(dc + hiss + sig))
		raw[i] = int16(clampInt(v, -32768, 32767))
	}

	out, stats := EnhanceJieliVoicePCM(raw, sr, true)
	if len(out) != len(raw) {
		t.Fatalf("expected full clip duration preserved (%d), got %d samples", len(raw), len(out))
	}
	if stats.ClicksRemoved < 2 {
		t.Fatalf("expected both table-drop click and stop-button pop to be removed, got ClicksRemoved=%d", stats.ClicksRemoved)
	}
	if stats.AppliedGainDB < 6.0 {
		t.Fatalf("expected speech AGC boost >= 6dB for quiet hands-free speech, got %.1fdB", stats.AppliedGainDB)
	}

	// Verify DC offset is eliminated and no full-scale +/-32768 clipping survives.
	var sum float64
	var peak int
	for _, s := range out {
		sum += float64(s)
		a := int(s)
		if a < 0 {
			a = -a
		}
		if a > peak {
			peak = a
		}
	}
	mean := math.Abs(sum / float64(len(out)))
	if mean > 60 {
		t.Fatalf("expected near-zero DC offset after HPF, got mean=%.1f", mean)
	}
	if peak >= 32500 {
		t.Fatalf("expected soft-limited peak < 32500 (stop pop removed), got peak=%d", peak)
	}

	// Verify the quiet trailing phrase (3.2s..4.2s) was boosted clearly.
	tailSpeechStart := int(3.3 * sr)
	tailSpeechEnd := int(4.1 * sr)
	var tailSq float64
	for _, s := range out[tailSpeechStart:tailSpeechEnd] {
		tailSq += float64(s) * float64(s)
	}
	tailRMS := math.Sqrt(tailSq / float64(tailSpeechEnd-tailSpeechStart))
	if tailRMS < 1200 {
		t.Fatalf("expected quiet trailing phrase to be lifted above 1200 RMS, got %.1f", tailRMS)
	}
}

func TestEnhanceJieliVoicePCMDoesNotBoostPureSilence(t *testing.T) {
	const sr = 16000
	raw := make([]int16, 3*sr)
	for i := 40; i < len(raw); i++ {
		tm := float64(i) / float64(sr)
		dc := 3000.0 * math.Exp(-tm/1.1)
		hiss := 220.0 * math.Sin(2*math.Pi*1900.0*tm)
		raw[i] = int16(clampInt(int(math.Round(dc+hiss)), -32768, 32767))
	}
	out, stats := EnhanceJieliVoicePCM(raw, sr, true)
	if stats.AppliedGainDB != 0 {
		t.Fatalf("pure noise/DC clip must not trigger AGC boost, got %.1fdB", stats.AppliedGainDB)
	}
	var sq float64
	for _, s := range out {
		sq += float64(s) * float64(s)
	}
	rms := math.Sqrt(sq / float64(len(out)))
	if rms > 200 {
		t.Fatalf("expected denoised & DC-blocked silence RMS < 200, got %.1f", rms)
	}
}

func TestEnhanceJieliVoicePCMNotchesBLERFWhineAndLevelsTrailingClause(t *testing.T) {
	const sr = 16000
	n := 7 * sr
	raw := make([]int16, n)

	// Deterministic LCG broadband ADC noise (~180 RMS) + 11.25ms BLE RF whine harmonics (1333/1422/1511/2844/5689 Hz)
	var seed uint32 = 0x12345678
	nextNoise := func() float64 {
		seed = seed*1664525 + 1013904223
		return (float64(int32(seed)) / 2147483648.0) * 310.0
	}

	for i := 0; i < n; i++ {
		tm := float64(i) / float64(sr)
		dc := 3100.0 * math.Exp(-tm/1.13)
		bleWhine := 155.0*math.Sin(2*math.Pi*1422.2*tm) +
			95.0*math.Sin(2*math.Pi*1333.3*tm) +
			85.0*math.Sin(2*math.Pi*1511.1*tm) +
			90.0*math.Sin(2*math.Pi*2844.4*tm) +
			65.0*math.Sin(2*math.Pi*5688.9*tm)
		var speech float64
		if i >= int(2.4*sr) && i < int(3.1*sr) {
			// Louder opening phrase ("我想知道")
			speech = 420.0*math.Sin(2*math.Pi*210.0*tm) + 290.0*math.Sin(2*math.Pi*630.0*tm)
		} else if i >= int(3.4*sr) && i < int(6.4*sr) {
			// Quiet trailing clause after lowering hand (~190 RMS, below 265 RMS noise floor!)
			speech = 195.0*math.Sin(2*math.Pi*195.0*tm) + 135.0*math.Sin(2*math.Pi*585.0*tm)
		}
		v := int(math.Round(dc + nextNoise() + bleWhine + speech))
		raw[i] = int16(clampInt(v, -32768, 32767))
	}

	out, _ := EnhanceJieliVoicePCM(raw, sr, false)
	segRMS := func(t0, t1 float64) float64 {
		i0, i1 := int(t0*sr), int(t1*sr)
		var sq float64
		for _, s := range out[i0:i1] {
			sq += float64(s) * float64(s)
		}
		return math.Sqrt(sq / float64(i1-i0))
	}

	silenceRMS := segRMS(0.4, 2.0)
	openRMS := segRMS(2.5, 3.0)
	trailRMS := segRMS(3.6, 6.2)

	if silenceRMS > 80 {
		t.Fatalf("expected BLE RF whine + background hiss gated below 80 RMS, got %.1f", silenceRMS)
	}
	if openRMS < 2500 || trailRMS < 2500 {
		t.Fatalf("expected both opening (%.1f) and quiet trailing clause (%.1f) lifted >= 2500 RMS", openRMS, trailRMS)
	}
	diffDB := math.Abs(20 * math.Log10(openRMS/trailRMS))
	if diffDB > 4.5 {
		t.Fatalf("expected syllabic leveler to equalize opening and trailing clauses within 4.5 dB, got %.1f dB (%.1f vs %.1f)", diffDB, openRMS, trailRMS)
	}
}

func TestReplayRealWAVDirectoryIfSet(t *testing.T) {
	inDir := os.Getenv("KREMOTE_REPLAY_WAV_DIR")
	outDir := os.Getenv("KREMOTE_REPLAY_OUT_DIR")
	if inDir == "" || outDir == "" {
		t.Skip("KREMOTE_REPLAY_WAV_DIR not set")
	}
	if err := os.MkdirAll(outDir, 0o755); err != nil {
		t.Fatal(err)
	}
	cases := []struct {
		name         string
		hasStopClick bool
	}{
		{"tap_raw.wav", true},
		{"tap_v0513_ok.wav", true},
		{"hold.wav", false},
	}
	for _, tc := range cases {
		rawBytes, err := os.ReadFile(filepath.Join(inDir, tc.name))
		if err != nil || len(rawBytes) <= 44 {
			continue
		}
		sr := int(binary.LittleEndian.Uint32(rawBytes[24:28]))
		payload := rawBytes[44:]
		pcm := make([]int16, len(payload)/2)
		for i := range pcm {
			pcm[i] = int16(binary.LittleEndian.Uint16(payload[i*2 : i*2+2]))
		}
		enh, stats := EnhanceJieliVoicePCM(pcm, sr, tc.hasStopClick)
		t.Logf("%s: in=%d out=%d clicks=%d floor=%.1f speech=%.1f gain=+%.1fdB",
			tc.name, stats.InSamples, stats.OutSamples, stats.ClicksRemoved, stats.NoiseFloor, stats.SpeechRMS, stats.AppliedGainDB)
		if err := os.WriteFile(filepath.Join(outDir, "go_"+tc.name), EncodeWAV(enh, sr), 0o644); err != nil {
			t.Fatal(err)
		}
	}
}
