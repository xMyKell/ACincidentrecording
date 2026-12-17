package main

import "testing"

func TestPacketPosition(t *testing.T) {
	a := uint64(1000000000)
	if pos, fallback := packetPosition(a, a+100000, a, 441, 0, true, 0); pos != 0 || fallback {
		t.Fatalf("valid first: %d %v", pos, fallback)
	}
	if pos, fallback := packetPosition(a, a+100000, a+999999999, 441, 0, true, 0); pos != 0 || !fallback {
		t.Fatalf("bad QPC first: %d %v", pos, fallback)
	}
	if pos, fallback := packetPosition(a, a+200000, 1, 441, 441, false, 0); pos != 441 || fallback {
		t.Fatalf("contiguous: %d %v", pos, fallback)
	}
	if pos, fallback := packetPosition(a, a+200000, 0, 441, 441, false, 5); pos != 441 || !fallback {
		t.Fatalf("bad QPC gap: %d %v", pos, fallback)
	}
	if p := pcmPeak([]byte{0, 128, 255, 127}); p != 32768 {
		t.Fatalf("peak %d", p)
	}
}

func TestRationalTime(t *testing.T) {
	for fps := 15; fps <= 60; fps++ {
		end := 180 * fps
		if ticks(end, fps) != ticks(180*sampleRate, sampleRate) {
			t.Fatal(fps)
		}
	}
}
