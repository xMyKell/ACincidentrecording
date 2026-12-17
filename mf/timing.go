package main

// Peak of little-endian signed 16-bit PCM, not of individual bytes.
func pcmPeak(b []byte) int {
	peak := 0
	for i := 0; i+1 < len(b); i += 2 {
		n := int(int16(le.Uint16(b[i : i+2])))
		if n < 0 {
			n = -n
		}
		if n > peak {
			peak = n
		}
	}
	return peak
}

// Align first/discontinuous packet using the QPC clock only if plausible.
// A bogus timestamp must never discard or silence an entire valid packet stream.
func packetPosition(anchor, now, qpc uint64, count, written int, first bool, flags uint32) (int, bool) {
	if !first && flags&1 == 0 {
		return written, false
	}
	if qpc == 0 || flags&4 != 0 || now < anchor {
		return written, true
	}
	age := int64(now) - int64(qpc)
	if age < -1000000 || age > 2500000 {
		return written, true
	}
	pos := int((int64(qpc) - int64(anchor)) * sampleRate / 10000000)
	if first {
		// Bound initial skew; allow partial overlap from pre-roll.
		if pos < -count || pos > sampleRate/4 {
			return written, true
		}
	} else if pos < written-count || pos > written+sampleRate/4 {
		return written, true
	}
	return pos, false
}
