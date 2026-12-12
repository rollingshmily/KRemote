package g9n9n

import (
	"slices"
	"testing"
)

func TestHandsFreeEdgesKeepQuietWordsAndInternalPauses(t *testing.T) {
	const sr = 16000
	pcm := make([]int16, 8*sr)
	for i := range pcm {
		amplitude := 210
		switch {
		case i >= 2*sr && i < 3*sr:
			amplitude = 1100
		case i >= 5*sr && i < 5*sr+1000:
			amplitude = 350 // quiet final syllable after a long pause
		}
		if i%2 == 0 {
			amplitude = -amplitude
		}
		pcm[i] = int16(1800 - i/100 + amplitude)
	}
	output := trimHandsFreeEdges(pcm, sr)
	if len(output) >= len(pcm) || len(output) == 0 {
		t.Fatalf("unexpected output length %d", len(output))
	}
	start := -1
	for i := range pcm {
		if &pcm[i] == &output[0] {
			start = i
			break
		}
	}
	if start < 0 || start > 2*sr-12000 || start+len(output) < 5*sr+1000+12000 ||
		!slices.Equal(output, pcm[start:start+len(output)]) {
		t.Fatal("lost quiet ending, protective padding, or internal audio")
	}
}

func TestHandsFreeEdgesLeaveAmbiguousAudio(t *testing.T) {
	for _, amplitude := range []int{0, 25, 300} {
		pcm := make([]int16, 4*16000)
		for i := range pcm {
			pcm[i] = int16(2400 - i/100 + amplitude*(2*(i%2)-1))
		}
		if got := trimHandsFreeEdges(pcm, 16000); len(got) != len(pcm) {
			t.Fatalf("uncertain clip was shortened from %d to %d", len(pcm), len(got))
		}
	}
}
