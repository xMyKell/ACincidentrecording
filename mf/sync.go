package main

import (
	"fmt"
	"math"
	"strconv"
	"strings"
)

// A two-way file handshake maps CSP's monotonic clock to Windows QPC.
// The two observations refer to the replay timeline, not to the start/stop hotkeys.
type syncWindow struct {
	start, slope float64
	calibrated   bool
}

func replayWindow(text string, anchor, ref, play uint64, seconds float64) syncWindow {
	fallback := syncWindow{start: float64(int64(play)-int64(anchor)) / 1e7, slope: 1}
	f := strings.Fields(text)
	if len(f) != 4 || ref == 0 {
		return fallback
	}
	q, e := strconv.ParseUint(f[0], 10, 64)
	if e != nil || q != ref {
		return fallback
	}
	x := make([]float64, 3)
	for i := range x {
		v, e := strconv.ParseFloat(f[i+1], 64)
		if e != nil || math.IsNaN(v) || math.IsInf(v, 0) {
			return fallback
		}
		x[i] = v
	}
	start := float64(int64(ref)-int64(anchor))/1e7 + x[0]
	if start < -0.5 || start > 25 || math.Abs(start-fallback.start) > 1 {
		return fallback
	}
	slope := 1.0
	if x[2] >= 0.5 && x[2] <= seconds+1 {
		k := (x[1] - x[0]) / x[2]
		if k >= 0.8 && k <= 1.2 {
			slope = k
		}
	}
	return syncWindow{start: start, slope: slope, calibrated: true}
}

// Determine sample cadence from packet timing, not the preselected video length.
// Reject grossly invalid clocks or incomplete streams; those are padded, not squeezed.
func measuredRate(written int, observedEnd float64) float64 {
	if observedEnd >= 2 && written > 0 {
		r := float64(written) / observedEnd
		if r >= sampleRate*0.85 && r <= sampleRate*1.2 {
			if math.Abs(r/sampleRate-1) >= 0.003 {
				return r
			}
		}
	}
	return sampleRate
}

// Sample the continuous captured timeline at the replay clock's start and cadence.
// Stereo pairs stay together. Samples outside the captured span are silence.
// Each camera is independent; no accumulated skew between passes.
func alignPCM(raw []byte, target int, window syncWindow, rate float64) ([]byte, int) {
	out := make([]byte, target*block)
	n := len(raw) / block
	valid := 0
	for i := 0; i < target; i++ {
		p := (window.start + float64(i)/sampleRate*window.slope) * rate
		if p < 0 || p >= float64(n) {
			continue
		}
		j := int(p)
		k := min(j+1, n-1)
		frac := p - float64(j)
		for c := 0; c < block; c += 2 {
			a := float64(int16(le.Uint16(raw[j*block+c:])))
			b := float64(int16(le.Uint16(raw[k*block+c:])))
			le.PutUint16(out[i*block+c:], uint16(int16(math.Round(a+(b-a)*frac))))
		}
		valid++
	}
	return out, valid
}
func syncDescription(w syncWindow, rate float64, raw, target int, observedEnd float64) string {
	return fmt.Sprintf("syncCalibrated=%t syncStartMs=%.2f replayClockRatio=%.6f effectiveSampleRate=%.2f rawTimelineSamples=%d rawTimelineSeconds=%.6f targetSamples=%d", w.calibrated, w.start*1000, w.slope, rate, raw, observedEnd, target)
}
