package g9n9n

import (
	"math"
	"sort"
)

// VoiceEnhanceStats summarizes the signal conditioning applied to a recorded voice clip.
type VoiceEnhanceStats struct {
	InSamples     int
	OutSamples    int
	ClicksRemoved int
	NoiseFloor    float64
	SpeechRMS     float64
	AppliedGainDB float64
}

// EnhanceJieliVoicePCM conditions 16 kHz decoded PCM from 0x011B compatible remotes:
//  1. 80 Hz high-pass filter removes the +3250 startup exponential DC drift and low-frequency thumps.
//  2. Smooth 50 ms startup fade-in removes the t=0 bias step (+4200..+5100).
//  3. De-clicker suppresses the second-press mechanical button pop in the last 220 ms (when hasStopClick)
//     as well as isolated short mechanical transients (e.g. setting the remote down on a table).
//  4. 512-point Hann STFT Decision-Directed Root-Wiener filter estimates unbiased noise PSD from the
//     quietest 90–1000 Hz voicing frames, deeply notches stationary >1.1 kHz BLE RF switching whine
//     (1422 / 2844 / 5689 Hz +-88.9 Hz sidebands), and preserves weak vowel formants.
//  5. Voicing-guided silence gate (-30 dB total background floor) + 300 ms syllabic leveler equalize
//     quiet trailing hands-free clauses to ~4200 RMS so cloud VAD (SiliconFlow SenseVoice fsmn-vad)
//     never drops the second half of a sentence.
func EnhanceJieliVoicePCM(pcm []int16, sampleRate int, hasStopClick bool) ([]int16, VoiceEnhanceStats) {
	if sampleRate <= 0 {
		sampleRate = 16000
	}
	n := len(pcm)
	stats := VoiceEnhanceStats{
		InSamples:  n,
		OutSamples: n,
	}
	// Leave synthetic sub-0.5s protocol test frames untouched.
	if n < sampleRate/2 {
		return pcm, stats
	}

	rawTailClip := -1
	if hasStopClick {
		tailScan := min(n, sampleRate*220/1000)
		for i := n - tailScan; i < n; i++ {
			if pcm[i] <= -32760 || pcm[i] >= 32760 {
				rawTailClip = i
				break
			}
		}
	}

	// 1. First-order 80 Hz high-pass filter (DC blocker).
	alpha := math.Exp(-2.0 * math.Pi * 80.0 / float64(sampleRate))
	y := make([]float64, n)
	prevX := float64(pcm[0])
	for i := 1; i < n; i++ {
		curX := float64(pcm[i])
		y[i] = alpha * (y[i-1] + curX - prevX)
		prevX = curX
	}

	// 2. Smooth 50 ms startup transient (0..12 ms mute, 12..50 ms raised-cosine fade-in).
	muteN := min(n, sampleRate*12/1000)
	fadeN := min(n, sampleRate*50/1000)
	for i := 0; i < muteN; i++ {
		y[i] = 0
	}
	if fadeN > muteN {
		span := float64(fadeN - muteN)
		for i := muteN; i < fadeN; i++ {
			w := 0.5 * (1.0 - math.Cos(math.Pi*float64(i-muteN)/span))
			y[i] *= w
		}
	}

	// 3. Mechanical click / stop-pop suppression using 10 ms windows.
	w10 := max(16, sampleRate/100)
	nw := n / w10
	if nw >= 10 {
		wRMS := make([]float64, nw)
		wPeak := make([]float64, nw)
		computeWindowMetrics(y, w10, wRMS, wPeak)

		noiseEst := math.Max(20.0, percentileFloat64(wRMS, 0.25))
		medRMS := math.Max(20.0, percentileFloat64(wRMS[:max(1, nw-22)], 0.50))
		speechPeakRef := math.Max(noiseEst*4.0, percentileFloat64(wPeak, 0.85))

		if hasStopClick {
			stopCut := rawTailClip
			tailSamples := min(n, sampleRate*200/1000)
			sampleThresh := math.Max(3500.0, math.Min(speechPeakRef*2.8, medRMS*3.6))
			for i := n - tailSamples; i < n; i++ {
				if math.Abs(y[i]) > sampleThresh {
					if stopCut < 0 || i < stopCut {
						stopCut = i
					}
					break
				}
			}
			if stopCut >= 0 {
				cut0 := max(0, stopCut-sampleRate*14/1000)
				fadeOut := max(1, sampleRate*12/1000)
				for i := cut0; i < n; i++ {
					if i < cut0+fadeOut {
						g := 1.0 - float64(i-cut0)/float64(fadeOut)
						y[i] *= g
					} else {
						y[i] = 0
					}
				}
				stats.ClicksRemoved++
				computeWindowMetrics(y, w10, wRMS, wPeak)
			}
		}

		// Suppress isolated short mechanical impacts (<= 60 ms core + 20 ms shell ringing) surrounded by quiet background.
		clickThresh := math.Max(4800.0, speechPeakRef*3.0)
		for k := 0; k < nw; {
			if wPeak[k] > clickThresh {
				kEnd := k + 1
				for kEnd < nw && kEnd-k <= 6 && wPeak[kEnd] > speechPeakRef*1.6 {
					kEnd++
				}
				preQuiet := k == 0 || meanSlice(wRMS[max(0, k-4):k]) < noiseEst*1.9
				postStart := min(nw, kEnd+2)
				postQuiet := postStart >= nw || meanSlice(wRMS[postStart:min(nw, postStart+4)]) < noiseEst*1.9
				if kEnd-k <= 6 && preQuiet && postQuiet {
					s0 := max(0, k*w10-w10/2)
					s1 := min(n, (kEnd+2)*w10)
					pkLocal := 1.0
					for i := s0; i < s1; i++ {
						if a := math.Abs(y[i]); a > pkLocal {
							pkLocal = a
						}
					}
					g := math.Min(1.0, (noiseEst*2.0)/pkLocal)
					for i := s0; i < s1; i++ {
						y[i] *= g
					}
					stats.ClicksRemoved++
					k = kEnd + 2
					continue
				}
				k = kEnd
			} else {
				k++
			}
		}
	}

	// 4. 512-point Hann STFT Decision-Directed Root-Wiener + BLE RF tonal whine notch.
	var frameVSNR []float64
	var highVoicingClip bool
	if n >= 1024 {
		y, frameVSNR, highVoicingClip = stftRootWienerDenoise(y, sampleRate)
	}

	// 5. Voicing-guided silence gate + 300 ms syllabic leveler (preserves full clip duration).
	blk := max(32, sampleRate/50) // 20 ms
	nb := (len(y) + blk - 1) / blk
	if nb >= 5 {
		bRMS := make([]float64, nb)
		bVSNR := make([]float64, nb)
		nonZero := make([]float64, 0, nb)
		const nFFT, hop = 512, 128
		for b := 0; b < nb; b++ {
			s0 := b * blk
			s1 := min(len(y), (b+1)*blk)
			r := rmsSlice(y[s0:s1])
			bRMS[b] = r
			if r > 1.0 {
				nonZero = append(nonZero, r)
			}
			if len(frameVSNR) > 0 {
				f0 := min(len(frameVSNR)-1, (s0+nFFT)/hop)
				f1 := min(len(frameVSNR), (s1+nFFT)/hop+1)
				if f1 > f0 {
					bVSNR[b] = meanSlice(frameVSNR[f0:f1])
				}
			}
		}

		noiseRMS := 10.0
		if len(nonZero) >= 5 {
			noiseRMS = math.Max(4.0, percentileFloat64(nonZero, 0.20))
		}
		stats.NoiseFloor = noiseRMS

		// 100 ms (5-block) centered moving average of voicing-band SNR.
		bvSmooth := smoothCentered(bVSNR, 2)
		trig := make([]bool, nb)
		trigCount := 0
		for b := 0; b < nb; b++ {
			if bvSmooth[b] > 1.45 {
				trig[b] = true
				trigCount++
			}
		}
		// Fallback for continuous near-field speech clips that have almost no silence baseline (<28% silence).
		if highVoicingClip && trigCount < max(2, nb/8) {
			for b := 0; b < nb; b++ {
				if bRMS[b] > math.Max(noiseRMS*1.65, 45.0) {
					if !trig[b] {
						trig[b] = true
						trigCount++
					}
				}
			}
		}

		if trigCount == 0 {
			// Pure background noise clip: suppress residual stationary floor without AGC boost.
			for i := range y {
				y[i] *= 0.25
			}
		} else {
			// 360 ms (18-block) hangover + 120 ms (6-block) pre-roll dilation so plosives and pauses stay intact.
			env := make([]bool, nb)
			hang := 0
			for b := 0; b < nb; b++ {
				if trig[b] {
					hang = 18
					env[b] = true
				} else if hang > 0 {
					hang--
					env[b] = true
				}
			}
			for b := 0; b < nb; b++ {
				if trig[b] {
					lo := max(0, b-6)
					for k := lo; k <= b; k++ {
						env[k] = true
					}
				}
			}

			speechVals := make([]float64, 0, nb)
			for b := 0; b < nb; b++ {
				if env[b] && bRMS[b] > 1.0 {
					speechVals = append(speechVals, bRMS[b])
				}
			}
			spRef := noiseRMS * 2.0
			if len(speechVals) > 0 {
				spRef = percentileFloat64(speechVals, 0.65)
			}
			stats.SpeechRMS = spRef
			const targetRMS = 4200.0
			refGain := math.Min(28.0, math.Max(1.2, targetRMS/math.Max(spRef, 1.0)))
			stats.AppliedGainDB = 20.0 * math.Log10(refGain)

			// 300 ms (15-block) smoothed RMS envelope lifts quiet trailing hands-free clauses to targetRMS.
			bRMSSmooth := smoothCentered(bRMS, 7)
			curG := 0.25
			for b := 0; b < nb; b++ {
				tgt := 0.25
				if env[b] {
					denom := math.Max(bRMSSmooth[b]+1.0, noiseRMS*1.15)
					tgt = math.Min(28.0, math.Max(1.5, targetRMS/denom))
				}
				stepAlpha := 0.09
				if tgt > curG {
					stepAlpha = 0.35
				}
				prevG := curG
				curG = prevG + stepAlpha*(tgt-prevG)
				s0 := b * blk
				s1 := min(len(y), (b+1)*blk)
				span := float64(max(1, s1-s0))
				for i := s0; i < s1; i++ {
					g := prevG + (curG-prevG)*float64(i-s0+1)/span
					y[i] *= g
				}
			}
		}
	}

	// Soft-knee saturation above +/-22000 to +/-30000.
	const knee = 22000.0
	const ceil = 30000.0
	const head = ceil - knee
	out := make([]int16, len(y))
	for i, v := range y {
		av := math.Abs(v)
		if av > knee {
			compressed := knee + head*math.Tanh((av-knee)/head)
			if v < 0 {
				v = -compressed
			} else {
				v = compressed
			}
		}
		iv := int(math.Round(v))
		out[i] = int16(clampInt(iv, -32767, 32767))
	}
	stats.OutSamples = len(out)
	return out, stats
}

func smoothCentered(vals []float64, halfWin int) []float64 {
	n := len(vals)
	out := make([]float64, n)
	if n == 0 {
		return out
	}
	w := 2*halfWin + 1
	// Match symmetric zero-padded moving average (np.convolve(..., ones(w)/w, mode="same")).
	invW := 1.0 / float64(w)
	for i := 0; i < n; i++ {
		lo := max(0, i-halfWin)
		hi := min(n, i+halfWin+1)
		var sum float64
		for k := lo; k < hi; k++ {
			sum += vals[k]
		}
		out[i] = sum * invW
	}
	return out
}

func computeWindowMetrics(y []float64, win int, outRMS, outPeak []float64) {
	for k := range outRMS {
		seg := y[k*win : (k+1)*win]
		var sq, pk float64
		for _, v := range seg {
			sq += v * v
			if a := math.Abs(v); a > pk {
				pk = a
			}
		}
		outRMS[k] = math.Sqrt(sq / float64(len(seg)))
		outPeak[k] = pk
	}
}

func rmsSlice(seg []float64) float64 {
	if len(seg) == 0 {
		return 0
	}
	var sq float64
	for _, v := range seg {
		sq += v * v
	}
	return math.Sqrt(sq / float64(len(seg)))
}

func meanSlice(seg []float64) float64 {
	if len(seg) == 0 {
		return 0
	}
	var s float64
	for _, v := range seg {
		s += v
	}
	return s / float64(len(seg))
}

func percentileFloat64(vals []float64, q float64) float64 {
	if len(vals) == 0 {
		return 0
	}
	cp := make([]float64, len(vals))
	copy(cp, vals)
	sort.Float64s(cp)
	if q <= 0 {
		return cp[0]
	}
	if q >= 1 {
		return cp[len(cp)-1]
	}
	pos := q * float64(len(cp)-1)
	lo := int(math.Floor(pos))
	hi := int(math.Ceil(pos))
	if lo == hi {
		return cp[lo]
	}
	frac := pos - float64(lo)
	return cp[lo]*(1.0-frac) + cp[hi]*frac
}

func stftRootWienerDenoise(in []float64, sampleRate int) ([]float64, []float64, bool) {
	const (
		nFFT      = 512
		hop       = 128
		bins      = nFFT/2 + 1
		overSub   = 1.15
		minGain   = 0.12
		tonalGain = 0.02
		powerExp  = 0.55
		ddAlpha   = 0.88
	)
	if sampleRate <= 0 {
		sampleRate = 16000
	}
	n := len(in)
	padLen := n + 2*nFFT
	pad := make([]float64, padLen)
	copy(pad[nFFT:nFFT+n], in)

	// Full Hann analysis + synthesis window (-31.5 dB sidelobes isolate BLE tonal lines cleanly).
	win := make([]float64, nFFT)
	winSq := make([]float64, nFFT)
	denomHann := float64(nFFT - 1)
	for i := 0; i < nFFT; i++ {
		h := 0.5 * (1.0 - math.Cos(2.0*math.Pi*float64(i)/denomHann))
		win[i] = h
		winSq[i] = h * h
	}

	bVoiceLo := max(1, int(math.Ceil(90.0*float64(nFFT)/float64(sampleRate))))
	bVoiceHi := min(bins-1, int(math.Floor(1000.0*float64(nFFT)/float64(sampleRate))))
	bTonalLo := max(bVoiceHi+1, int(math.Ceil(1100.0*float64(nFFT)/float64(sampleRate))))

	numFrames := (padLen-nFFT)/hop + 1
	specRe := make([][bins]float64, numFrames)
	specIm := make([][bins]float64, numFrames)
	mag2 := make([][bins]float64, numFrames)
	frameEnergy := make([]float64, numFrames)
	voicingE := make([]float64, numFrames)
	maxEnergy := 0.0

	var re, im [nFFT]float64
	for f := 0; f < numFrames; f++ {
		off := f * hop
		for i := 0; i < nFFT; i++ {
			re[i] = pad[off+i] * win[i]
			im[i] = 0
		}
		fft512(&re, &im, false)
		var eSum, vSum float64
		for b := 0; b < bins; b++ {
			r, m := re[b], im[b]
			specRe[f][b] = r
			specIm[f][b] = m
			p := r*r + m*m
			mag2[f][b] = p
			eSum += p
			if b >= bVoiceLo && b <= bVoiceHi {
				vSum += p
			}
		}
		fe := eSum / float64(bins)
		frameEnergy[f] = fe
		voicingE[f] = vSum
		if fe > maxEnergy {
			maxEnergy = fe
		}
	}

	i0 := nFFT/hop + 4
	i1 := max(i0+10, numFrames-nFFT/hop-25)
	if i1 > numFrames {
		i1 = numFrames
	}
	interior := make([]int, 0, max(16, i1-i0))
	minValidE := maxEnergy * 1e-5
	for f := i0; f < i1; f++ {
		if frameEnergy[f] > minValidE {
			interior = append(interior, f)
		}
	}
	if len(interior) < 10 {
		interior = interior[:0]
		for f, fe := range frameEnergy {
			if fe > minValidE {
				interior = append(interior, f)
			}
		}
	}
	if len(interior) < 8 {
		interior = interior[:0]
		for f := 0; f < numFrames; f++ {
			interior = append(interior, f)
		}
	}

	// Rank frames by 90–1000 Hz voicing energy so stationary >1.1 kHz BLE RF whine never biases selection.
	sort.Slice(interior, func(a, b int) bool {
		return voicingE[interior[a]] < voicingE[interior[b]]
	})
	nNoise := max(8, int(float64(len(interior))*0.28))
	if nNoise > len(interior) {
		nNoise = len(interior)
	}
	noiseIdx := interior[:nNoise]

	// Unbiased arithmetic mean PSD per bin across the quietest voicing frames.
	var noiseMean [bins]float64
	invNoise := 1.0 / float64(nNoise)
	for b := 0; b < bins; b++ {
		var s float64
		for _, f := range noiseIdx {
			s += mag2[f][b]
		}
		noiseMean[b] = math.Max(1e-6, s*invNoise)
	}

	// Detect stationary narrowband BLE RF switching whine peaks (>1.1 kHz, >1.65x local 21-bin median).
	var tonalFactor [bins]float64
	var floorVec [bins]float64
	for b := 0; b < bins; b++ {
		tonalFactor[b] = 1.0
		floorVec[b] = minGain
		if b >= bTonalLo {
			lo := max(1, b-10)
			hi := min(bins, b+11)
			locMed := percentileFloat64(noiseMean[lo:hi], 0.50) + 1e-6
			if noiseMean[b] > 1.65*locMed {
				tonalFactor[b] = 2.4
				floorVec[b] = tonalGain
			}
		}
	}

	noiseVoicing := make([]float64, nNoise)
	for i, f := range noiseIdx {
		noiseVoicing[i] = voicingE[f]
	}
	// Minimum voicing floor (~16 RMS equivalent in 90–1000 Hz) prevents pure digital/HF-hiss clips from triggering VAD.
	const minVoicingFloor = 1.5e6
	voicingNoiseP80 := math.Max(minVoicingFloor, percentileFloat64(noiseVoicing, 0.80))

	allInteriorVoicing := make([]float64, len(interior))
	for i, f := range interior {
		allInteriorVoicing[i] = voicingE[f]
	}
	highVoicingClip := len(allInteriorVoicing) > 0 && percentileFloat64(allInteriorVoicing, 0.85) > minVoicingFloor*25.0

	var prevCleanPow [bins]float64
	for b := 0; b < bins; b++ {
		prevCleanPow[b] = noiseMean[b] * 0.05
	}

	frameVSNR := make([]float64, numFrames)
	out := make([]float64, padLen)
	wSum := make([]float64, padLen)
	var curGain, smoothGain [bins]float64

	for f := 0; f < numFrames; f++ {
		frameVSNR[f] = voicingE[f] / voicingNoiseP80
		for b := 0; b < bins; b++ {
			effNoise := noiseMean[b] * overSub * tonalFactor[b]
			postSNR := mag2[f][b]/effNoise - 1.0
			if postSNR < 0 {
				postSNR = 0
			}
			priorSNR := ddAlpha*(prevCleanPow[b]/effNoise) + (1.0-ddAlpha)*postSNR
			curGain[b] = math.Pow(priorSNR/(1.0+priorSNR), powerExp)
		}
		// 3-tap frequency smoothing [0.22, 0.56, 0.22]
		smoothGain[0] = curGain[0]
		smoothGain[bins-1] = curGain[bins-1]
		for b := 1; b < bins-1; b++ {
			smoothGain[b] = 0.22*curGain[b-1] + 0.56*curGain[b] + 0.22*curGain[b+1]
		}
		for b := 0; b < bins; b++ {
			g := smoothGain[b]
			if g < floorVec[b] {
				g = floorVec[b]
			} else if g > 1.0 {
				g = 1.0
			}
			re[b] = specRe[f][b] * g
			im[b] = specIm[f][b] * g
			prevCleanPow[b] = mag2[f][b] * g * g
		}
		// Reconstruct conjugate-symmetric upper half for real IFFT.
		for b := 1; b < nFFT/2; b++ {
			re[nFFT-b] = re[b]
			im[nFFT-b] = -im[b]
		}
		fft512(&re, &im, true)

		off := f * hop
		for i := 0; i < nFFT; i++ {
			out[off+i] += re[i] * win[i]
			wSum[off+i] += winSq[i]
		}
	}

	res := make([]float64, n)
	for i := 0; i < n; i++ {
		ws := wSum[nFFT+i]
		if ws > 1e-8 {
			res[i] = out[nFFT+i] / ws
		} else {
			res[i] = in[i]
		}
	}
	return res, frameVSNR, highVoicingClip
}

// fft512 performs an in-place radix-2 complex FFT (or IFFT when inverse=true) of length 512.
func fft512(re, im *[512]float64, inverse bool) {
	const n = 512
	j := 0
	for i := 1; i < n; i++ {
		bit := n >> 1
		for ; j&bit != 0; bit >>= 1 {
			j ^= bit
		}
		j ^= bit
		if i < j {
			re[i], re[j] = re[j], re[i]
			im[i], im[j] = im[j], im[i]
		}
	}

	sign := -1.0
	if inverse {
		sign = 1.0
	}
	for length := 2; length <= n; length <<= 1 {
		half := length >> 1
		ang := sign * 2.0 * math.Pi / float64(length)
		wStepRe := math.Cos(ang)
		wStepIm := math.Sin(ang)
		for start := 0; start < n; start += length {
			wRe, wIm := 1.0, 0.0
			for k := 0; k < half; k++ {
				uIdx := start + k
				vIdx := uIdx + half
				tr := wRe*re[vIdx] - wIm*im[vIdx]
				ti := wRe*im[vIdx] + wIm*re[vIdx]
				re[vIdx] = re[uIdx] - tr
				im[vIdx] = im[uIdx] - ti
				re[uIdx] += tr
				im[uIdx] += ti
				nextWRe := wRe*wStepRe - wIm*wStepIm
				wIm = wRe*wStepIm + wIm*wStepRe
				wRe = nextWRe
			}
		}
	}

	if inverse {
		invN := 1.0 / float64(n)
		for i := 0; i < n; i++ {
			re[i] *= invN
			im[i] *= invN
		}
	}
}
