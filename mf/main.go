package main

import (
	"encoding/hex"
	"fmt"
	"os"
	"strconv"
	"strings"
)

// CSP can construct a command line differently from a conventional shell.
// A single ASCII token avoids quoting and path-encoding issues, including
// launchers which consume the first argument as argv[0].
func decodeRequest(argv []string) ([]string, error) {
	for _, arg := range argv {
		for _, field := range strings.Fields(arg) {
			field = strings.Trim(field, "\"")
			if !strings.HasPrefix(field, "ACIR1_") {
				continue
			}
			parts := strings.Split(strings.TrimPrefix(field, "ACIR1_"), "_")
			args := make([]string, len(parts))
			for i, p := range parts {
				b, err := hex.DecodeString(p)
				if err != nil {
					return nil, fmt.Errorf("invalid ACIR1 request field %d", i)
				}
				args[i] = string(b)
			}
			return args, nil
		}
	}
	// Conventional invocation (for backwards compatibility and developer tests).
	if len(argv) > 1 {
		return argv[1:], nil
	}
	return nil, fmt.Errorf("ACIR helper: capture or encode required (argc=%d)", len(argv))
}

// Accept the active AC virtual-key code, never silently send a different key.
func parseReplayKey(args []string) (uintptr, error) {
	if len(args) == 0 {
		return 0x20, nil
	}
	if len(args) != 1 {
		return 0, fmt.Errorf("expected one replay key")
	}
	n, e := strconv.ParseInt(args[0], 0, 32)
	if e != nil || n < 1 || n > 254 || n == 0x10 || n == 0x11 || n == 0x12 || (n >= 0xa0 && n <= 0xa5) {
		return 0, fmt.Errorf("invalid PAUSE_REPLAY key: %s", args[0])
	}
	return uintptr(n), nil
}

func main() {
	args, e := decodeRequest(os.Args)
	if e == nil {
		switch args[0] {
		case "encode":
			e = runEncode(args[1:])
		case "capture":
			e = runCapture(args[1:])
		case "pause":
			e = runPause(args[1:])
		default:
			e = fmt.Errorf("unknown mode (argc=%d, ACIR1 request not recognized or invalid)", len(os.Args))
		}
	}
	if e != nil {
		fmt.Fprintln(os.Stderr, e)
		os.Exit(1)
	}
}
