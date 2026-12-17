package main

import (
	"math"
	"testing"
)

func TestReplayClock(t *testing.T) {
	a := uint64(1000000000)
	ref := a + 2000000
	play := a + 5000000
	w := replayWindow("1002000000 0.3 4.34 4", a, ref, play, 4)
	if !w.calibrated || math.Abs(w.start-.5) > 1e-8 || math.Abs(w.slope-1.01) > 1e-8 {
		t.Fatalf("bad mapping %+v", w)
	}
	w = replayWindow("0 0 0 0", a, ref, play, 4)
	if w.calibrated || w.start != .5 || w.slope != 1 {
		t.Fatalf("bad fallback %+v", w)
	}
}

func TestAlignPCMOffsetAndRate(t *testing.T) {
	// 48k actual samples carried in an otherwise nominal 44.1k stream;
	// impulse at 1.5s, replay begins at .5s. It must land at exactly 1s.
	rate := 48000.
	raw := make([]byte, 4*int(rate)*block)
	for i := int(1.5 * rate); i < int(1.5*rate)+200; i++ {
		le.PutUint16(raw[i*block:], 20000)
		le.PutUint16(raw[i*block+2:], 10000)
	}
	r := measuredRate(len(raw)/block, 4)
	if r != rate {
		t.Fatalf("rate: %f", r)
	}
	out, n := alignPCM(raw, 2*sampleRate, syncWindow{start: .5, slope: 1, calibrated: true}, r)
	if n != 2*sampleRate || len(out) != 2*sampleRate*block {
		t.Fatal("length")
	}
	p := sampleRate * block
	if le.Uint16(out[p:]) != 20000 || le.Uint16(out[p+2:]) != 10000 || le.Uint16(out[p-block:]) != 0 {
		t.Fatal("impulse or stereo alignment wrong")
	}
	// Short/missing data is never stretched to fill a clip.
	out, n = alignPCM(raw[:int(rate)*block], 2*sampleRate, syncWindow{start: .5, slope: 1}, r)
	if n != sampleRate/2 || pcmPeak(out[n*block:]) != 0 {
		t.Fatalf("padding: %d", n)
	}
	if measuredRate(100, 10) != sampleRate {
		t.Fatal("grossly incomplete capture was stretched")
	}
}

func TestAlignReplayDrift(t *testing.T) {
	raw := make([]byte, 5*sampleRate*block)
	at := int(2.5 * sampleRate)
	le.PutUint16(raw[at*block:], 12345)
	out, _ := alignPCM(raw, 3*sampleRate, syncWindow{start: .4, slope: 1.05}, sampleRate)
	if le.Uint16(out[2*sampleRate*block:]) != 12345 {
		t.Fatal("replay drift not corrected")
	}
}
