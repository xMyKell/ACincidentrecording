package main

import (
	"encoding/hex"
	"reflect"
	"strings"
	"testing"
)

func TestDecodeRequest(t *testing.T) {
	for _, want := range [][]string{{"capture", `C:\Users\Łukasz\Moje filmy\ACIR audio.1`, "4.25"}, {"mux", `C:\moje pliki\wejście.avi`, `C:\moje pliki\wyjście.avi`, `C:\moje pliki\音声`, "120"}, {"pause"}} {
		parts := make([]string, len(want))
		for i, v := range want {
			parts[i] = hex.EncodeToString([]byte(v))
		}
		token := "ACIR1_" + strings.Join(parts, "_")
		cases := [][]string{{"helper.exe", token, token}, {token, token}, {token}, {"helper.exe", `"` + token + ` ` + token + `"`}, append([]string{"helper.exe"}, want...)}
		for _, argv := range cases {
			got, e := decodeRequest(argv)
			if e != nil || !reflect.DeepEqual(got, want) {
				t.Fatalf("argv %q: got %q, err %v, want %q", argv, got, e, want)
			}
		}
	}
	if _, e := decodeRequest([]string{"helper.exe", "ACIR1_zz"}); e == nil {
		t.Fatal("malformed token accepted")
	}
}

func TestReplayKey(t *testing.T) {
	for _, tc := range []struct {
		a    []string
		want uintptr
	}{{nil, 32}, {[]string{"0x20"}, 32}, {[]string{"80"}, 80}, {[]string{"-1"}, 0}, {[]string{"17"}, 0}, {[]string{"256"}, 0}} {
		got, e := parseReplayKey(tc.a)
		if got != tc.want || (e != nil) != (tc.want == 0) {
			t.Fatalf("key %v: %d %v", tc.a, got, e)
		}
	}
}
