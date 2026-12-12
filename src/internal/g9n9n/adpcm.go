package g9n9n

import (
	"encoding/binary"
	"math"
	"sort"
)

var imaStepTable = [89]int{
	7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31,
	34, 37, 41, 45, 50, 55, 60, 66, 73, 80, 88, 97, 107, 118, 130,
	143, 157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449,
	494, 544, 598, 658, 724, 796, 876, 963, 1060, 1166, 1282, 1411,
	1552, 1707, 1878, 2066, 2272, 2499, 2749, 3024, 3327, 3660, 4026,
	4428, 4871, 5358, 5894, 6484, 7132, 7845, 8630, 9493, 10442,
	11487, 12635, 13899, 15289, 16818, 18500, 20350, 22385, 24623,
	27086, 29794, 32767,
}

var imaIndexTable = [8]int{-1, -1, -1, -1, 2, 4, 6, 8}

func clampInt(v, lo, hi int) int {
	if v < lo {
		return lo
	}
	if v > hi {
		return hi
	}
	return v
}

// IMAADPCMDecoder decodes high-nibble-first 4-bit IMA-ADPCM (used by G9N9N, RC001/RC003, T1-Remote).
type IMAADPCMDecoder struct {
	Predictor int
	StepIndex int
}

func (d *IMAADPCMDecoder) Reset(predictor, stepIndex int) {
	d.Predictor = clampInt(predictor, -32768, 32767)
	d.StepIndex = clampInt(stepIndex, 0, 88)
}

func (d *IMAADPCMDecoder) Decode(data []byte) []int16 {
	samples := make([]int16, 0, len(data)*2)
	for _, b := range data {
		samples = append(samples, d.decodeNibble(int(b>>4)))
		samples = append(samples, d.decodeNibble(int(b&0x0F)))
	}
	return samples
}

func (d *IMAADPCMDecoder) decodeNibble(nibble int) int16 {
	step := imaStepTable[d.StepIndex]
	diff := step >> 3
	if nibble&1 != 0 {
		diff += step >> 2
	}
	if nibble&2 != 0 {
		diff += step >> 1
	}
	if nibble&4 != 0 {
		diff += step
	}
	if nibble&8 != 0 {
		d.Predictor -= diff
	} else {
		d.Predictor += diff
	}
	d.Predictor = clampInt(d.Predictor, -32768, 32767)
	d.StepIndex = clampInt(d.StepIndex+imaIndexTable[nibble&7], 0, 88)
	return int16(d.Predictor)
}

// PCMPostprocessor applies causal binomial FIR smoothing and optional gain.
type PCMPostprocessor struct {
	hasPrev   bool
	previous  int
	preceding int
}

func (p *PCMPostprocessor) Reset() {
	p.hasPrev = false
	p.previous = 0
	p.preceding = 0
}

func (p *PCMPostprocessor) Process(input []int16, gainDB float64) []int16 {
	return p.ProcessWithSmoothing(input, gainDB, true)
}

func (p *PCMPostprocessor) ProcessWithSmoothing(input []int16, gainDB float64, smooth bool) []int16 {
	if math.IsNaN(gainDB) || math.IsInf(gainDB, 0) {
		gainDB = 0
	}
	if gainDB > 24 {
		gainDB = 24
	} else if gainDB < -24 {
		gainDB = -24
	}
	gain := math.Pow(10.0, gainDB/20.0)
	gainQ14 := int(math.Round(gain * 16384.0))
	out := make([]int16, len(input))
	for i, s := range input {
		val := int(s)
		filtered := val
		if smooth {
			last := val
			beforeLast := val
			if p.hasPrev {
				last = p.previous
				beforeLast = p.preceding
			} else {
				p.hasPrev = true
			}
			filtered = (beforeLast + 2*last + val) >> 2
			p.preceding = last
			p.previous = val
		} else {
			p.hasPrev = true
			p.preceding = p.previous
			p.previous = val
		}
		prod := filtered * gainQ14
		var scaled int
		if prod >= 0 {
			scaled = (prod + 8192) >> 14
		} else {
			scaled = (prod - 8192) >> 14
		}
		out[i] = int16(clampInt(scaled, -32768, 32767))
	}
	return out
}

// ATVVAudioDecoder accumulates ATVV ADPCM frames, applies control sync at frame boundaries, and decodes PCM.
type ATVVAudioDecoder struct {
	decoder       IMAADPCMDecoder
	post          PCMPostprocessor
	pending       []byte
	hasSync       bool
	syncPredictor int
	syncStepIndex int
	framesBefore  int
	GainDB        float64
	SampleRate    int
}

func (a *ATVVAudioDecoder) Reset() {
	a.decoder.Reset(0, 0)
	a.post.Reset()
	a.pending = nil
	a.hasSync = false
	a.framesBefore = 0
}

func (a *ATVVAudioDecoder) Synchronize(predictor, stepIndex int) {
	a.syncPredictor = predictor
	a.syncStepIndex = stepIndex
	a.hasSync = true
	if len(a.pending) > 0 {
		a.framesBefore = 1
	} else {
		a.framesBefore = 0
	}
}

func (a *ATVVAudioDecoder) Append(data []byte, frameSize int) []int16 {
	if frameSize < 1 || frameSize > 512 {
		return nil
	}
	a.pending = append(a.pending, data...)
	if len(a.pending) < frameSize {
		return nil
	}
	var out []int16
	off := 0
	for len(a.pending)-off >= frameSize {
		frame := a.pending[off : off+frameSize]
		off += frameSize
		out = append(out, a.decodeFrame(frame)...)
	}
	if off == len(a.pending) {
		a.pending = a.pending[:0]
	} else {
		rem := len(a.pending) - off
		copy(a.pending[:rem], a.pending[off:])
		a.pending = a.pending[:rem]
	}
	return out
}

func (a *ATVVAudioDecoder) Flush(frameSize int) []int16 {
	if len(a.pending) == 0 || frameSize < 1 || frameSize > 512 {
		a.pending = nil
		return nil
	}
	frame := append([]byte(nil), a.pending...)
	a.pending = nil
	return a.decodeFrame(frame)
}

func (a *ATVVAudioDecoder) decodeFrame(frame []byte) []int16 {
	// Only apply causal binomial low-pass smoothing on 8 kHz narrowband streams (e.g. ZTKA-IR57).
	// On native 16 kHz streams, (1,2,1)/4 attenuates 3–6 kHz Mandarin sibilants/aspirates by 3–17 dB.
	smooth := a.SampleRate > 0 && a.SampleRate <= 8000
	// ZTKA-IR57 compatible remotes report 134-byte frames with a 6-byte in-band ADPCM header.
	if len(frame) == 134 && !a.hasSync {
		pred := int(int16(binary.BigEndian.Uint16(frame[3:5])))
		stepIdx := int(frame[5])
		a.decoder.Reset(pred, stepIdx)
		return a.post.ProcessWithSmoothing(a.decoder.Decode(frame[6:]), a.GainDB, true)
	}
	if a.hasSync && a.framesBefore == 0 {
		a.decoder.Reset(a.syncPredictor, a.syncStepIndex)
		a.hasSync = false
	}
	if a.framesBefore > 0 {
		a.framesBefore--
	}
	return a.post.ProcessWithSmoothing(a.decoder.Decode(frame), a.GainDB, smooth)
}

// A second physical press can produce a very short full-scale pop in the
// last packets of a hands-free stream. Limit only a clipped ending following
// a quiet lead-in. Leave normal speech and the length of the clip intact.
func attenuateStopClick(pcm []int16, sampleRate int) bool {
	tail := sampleRate * 32 / 1000
	lead := sampleRate * 40 / 1000
	attack := sampleRate * 2 / 1000
	if attack < 1 || len(pcm) < tail+lead+attack {
		return false
	}
	for i := len(pcm) - tail; i < len(pcm); i++ {
		if pcm[i] != -32768 && pcm[i] != 32767 {
			continue
		}
		start := i - attack
		peak := 1
		for _, v := range pcm[start-lead : start] {
			a := int(v)
			if a < 0 {
				a = -a
			}
			if a > peak {
				peak = a
			}
		}
		if peak > 2048 {
			return false
		}
		// Ramp down ahead of the clip so the repair does not introduce a click.
		gain := math.Max(512, float64(peak)*2) / 32768
		for j := start; j < len(pcm); j++ {
			g := gain
			if j < i {
				g = 1 - (1-gain)*float64(j-start)/float64(attack)
			}
			pcm[j] = int16(math.Round(float64(pcm[j]) * g))
		}
		return true
	}
	return false
}

// trimHandsFreeEdges leaves the speech samples and pauses inside an utterance
// intact. Center each 20 ms window for measurement only: this remote can have
// a large, slowly decaying DC offset even when nobody is speaking.
func trimHandsFreeEdges(pcm []int16, sampleRate int) []int16 {
	win := sampleRate / 50
	if win < 1 || len(pcm)/win < 100 {
		return pcm
	}
	levels := make([]float64, (len(pcm)+win-1)/win)
	for i := range levels {
		frame := pcm[i*win : min((i+1)*win, len(pcm))]
		var sum, squares float64
		for _, sample := range frame {
			v := float64(sample)
			sum += v
			squares += v * v
		}
		n := float64(len(frame))
		levels[i] = math.Sqrt(math.Max(0, squares/n-(sum/n)*(sum/n)))
	}
	ranked := append([]float64(nil), levels...)
	sort.Float64s(ranked)
	n := len(ranked)
	floor := math.Max(16, ranked[n/5])
	// Require a stable noise floor and multiple windows clearly above it.
	// Flat noise, continuously changing background or faint-only clips
	// provide too little evidence to shorten the recording.
	if ranked[n*3/10] > 1.4*math.Max(16, ranked[n/10]) || ranked[n*95/100] < 2*floor {
		return pcm
	}
	first, last, prev := -1, -1, -3
	for i, level := range levels {
		if level < 1.4*floor {
			continue
		}
		// Two nearby active windows preserve even brief syllables. Keep
		// strong isolated transients too; they could be a consonant.
		if i-prev <= 2 {
			if first < 0 {
				first = prev
			}
			last = i
		} else if level >= 4*floor {
			if first < 0 {
				first = i
			}
			last = i
		}
		prev = i
	}
	if first < 0 {
		return pcm
	}
	pad := sampleRate * 8 / 10
	start := max(0, first*win-pad)
	end := min(len(pcm), (last+1)*win+pad)
	return pcm[start:end]
}

// TrimSilence removes leading/trailing near-silent audio (20ms RMS windows) keeping ~250ms padding,
// which shrinks the WAV upload over slow Kindle Wi-Fi without touching the speech itself.
func TrimSilence(pcm []int16, sampleRate int) []int16 {
	if sampleRate <= 0 {
		sampleRate = 16000
	}
	win := sampleRate / 50
	if win <= 0 || len(pcm) < win*10 {
		return pcm
	}
	nWin := len(pcm) / win
	energies := make([]float64, nWin)
	peak := 0.0
	for w := 0; w < nWin; w++ {
		var sum float64
		for _, v := range pcm[w*win : (w+1)*win] {
			f := float64(v)
			sum += f * f
		}
		e := math.Sqrt(sum / float64(win))
		energies[w] = e
		if e > peak {
			peak = e
		}
	}
	if peak < 300 {
		return pcm // whole clip quiet: let ASR decide
	}
	thr := math.Max(180, peak*0.06)
	first, last := -1, -1
	for w, e := range energies {
		if e >= thr {
			if first < 0 {
				first = w
			}
			last = w
		}
	}
	if first < 0 {
		return pcm
	}
	pad := sampleRate / 4
	start := first*win - pad
	if start < 0 {
		start = 0
	}
	end := (last+1)*win + pad
	if end > len(pcm) {
		end = len(pcm)
	}
	return pcm[start:end]
}

// EncodeWAV wraps mono 16-bit PCM samples into a standard 44-byte RIFF/WAVE container.
func EncodeWAV(samples []int16, sampleRate int) []byte {
	if sampleRate <= 0 {
		sampleRate = 16000
	}
	dataBytes := len(samples) * 2
	buf := make([]byte, 44+dataBytes)
	copy(buf[0:4], "RIFF")
	binary.LittleEndian.PutUint32(buf[4:8], uint32(36+dataBytes))
	copy(buf[8:12], "WAVE")
	copy(buf[12:16], "fmt ")
	binary.LittleEndian.PutUint32(buf[16:20], 16) // PCM fmt chunk size
	binary.LittleEndian.PutUint16(buf[20:22], 1)  // AudioFormat = PCM
	binary.LittleEndian.PutUint16(buf[22:24], 1)  // NumChannels = 1
	binary.LittleEndian.PutUint32(buf[24:28], uint32(sampleRate))
	binary.LittleEndian.PutUint32(buf[28:32], uint32(sampleRate*2)) // ByteRate
	binary.LittleEndian.PutUint16(buf[32:34], 2)                    // BlockAlign
	binary.LittleEndian.PutUint16(buf[34:36], 16)                   // BitsPerSample
	copy(buf[36:40], "data")
	binary.LittleEndian.PutUint32(buf[40:44], uint32(dataBytes))
	for i, s := range samples {
		binary.LittleEndian.PutUint16(buf[44+i*2:44+i*2+2], uint16(s))
	}
	return buf
}
