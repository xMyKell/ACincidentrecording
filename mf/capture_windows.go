//go:build windows

package main

import (
	"encoding/binary"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync/atomic"
	"syscall"
	"time"
	"unsafe"
)

var ole = syscall.NewLazyDLL("ole32.dll")
var mm = syscall.NewLazyDLL("Mmdevapi.dll")
var k32 = syscall.NewLazyDLL("kernel32.dll")
var user = syscall.NewLazyDLL("user32.dll")
var iidAudio = syscall.GUID{Data1: 0x1cb9ad4c, Data2: 0xdbfa, Data3: 0x4c32, Data4: [8]byte{0xb1, 0x78, 0xc2, 0xf5, 0x68, 0xa7, 0x03, 0xb2}}
var iidCapture = syscall.GUID{Data1: 0xc8adbd64, Data2: 0xe71e, Data3: 0x48a0, Data4: [8]byte{0xa4, 0xde, 0x18, 0x5c, 0x39, 0x5c, 0xd3, 0x17}}
var iidHandler = syscall.GUID{Data1: 0x41d949ab, Data2: 0x9862, Data3: 0x444a, Data4: [8]byte{0x80, 0xf6, 0xc2, 0x61, 0x33, 0x4d, 0xa5, 0xeb}}
var iidAgile = syscall.GUID{Data1: 0x94ea2b94, Data2: 0xe9cc, Data3: 0x49e0, Data4: [8]byte{0xc0, 0xff, 0xee, 0x64, 0xca, 0x8f, 0x5b, 0x90}}
var iidUnknown = syscall.GUID{Data4: [8]byte{0xc0, 0, 0, 0, 0, 0, 0, 0x46}}

func ptr[T any](v *T) uintptr { return uintptr(unsafe.Pointer(v)) }
func method(o uintptr, slot int, args ...uintptr) uintptr {
	vt := *(*uintptr)(unsafe.Pointer(o))
	m := *(*uintptr)(unsafe.Pointer(vt + uintptr(slot)*8))
	r, _, _ := syscall.SyscallN(m, append([]uintptr{o}, args...)...)
	return r
}
func hr(r uintptr, what string) error {
	if int32(r) < 0 {
		return fmt.Errorf("%s: HRESULT 0x%08x", what, uint32(r))
	}
	return nil
}
func release(o uintptr) {
	if o != 0 {
		method(o, 2)
	}
}

var activation = make(chan activationResult, 1)

type activationResult struct {
	obj uintptr
	err error
}

var refs atomic.Int32
var vtbl [4]uintptr
var handler struct{ vt *[4]uintptr }
var activationParams [3]uint32
var activationVariant [24]byte

func qi(this, iid, out uintptr) uintptr {
	if out == 0 || iid == 0 {
		return 0x80004003
	}
	*(*uintptr)(unsafe.Pointer(out)) = 0
	g := *(*syscall.GUID)(unsafe.Pointer(iid))
	if g == iidUnknown || g == iidAgile || g == iidHandler {
		*(*uintptr)(unsafe.Pointer(out)) = this
		refs.Add(1)
		return 0
	}
	return 0x80004002
}
func addref(this uintptr) uintptr { return uintptr(refs.Add(1)) }
func relref(this uintptr) uintptr { return uintptr(refs.Add(-1)) }
func complete(this, operation uintptr) uintptr {
	var code uint32
	var obj uintptr
	r := method(operation, 3, ptr(&code), ptr(&obj))
	e := hr(r, "GetActivateResult")
	if e == nil {
		e = hr(uintptr(code), "process loopback activation")
	}
	activation <- activationResult{obj, e}
	return 0
}
func activate(pid uint32) (uintptr, error) {
	vtbl = [4]uintptr{syscall.NewCallback(qi), syscall.NewCallback(addref), syscall.NewCallback(relref), syscall.NewCallback(complete)}
	handler.vt = &vtbl
	refs.Store(1)
	// AUDIOCLIENT_ACTIVATION_PARAMS: process loopback, include process tree.
	activationParams = [3]uint32{1, pid, 0}
	variant := &activationVariant
	binary.LittleEndian.PutUint16(variant[:2], 65)
	binary.LittleEndian.PutUint32(variant[8:12], 12)
	binary.LittleEndian.PutUint64(variant[16:24], uint64(ptr(&activationParams)))
	device, _ := syscall.UTF16PtrFromString("VAD\\Process_Loopback")
	var op uintptr
	r, _, _ := mm.NewProc("ActivateAudioInterfaceAsync").Call(ptr(device), ptr(&iidAudio), ptr(variant), ptr(&handler), ptr(&op))
	if e := hr(r, "ActivateAudioInterfaceAsync (Windows process loopback)"); e != nil {
		return 0, e
	}
	defer release(op)
	select {
	case a := <-activation:
		return a.obj, a.err
	case <-time.After(8 * time.Second):
		return 0, errors.New("WASAPI activation timeout")
	}
}
func foregroundPID() uint32 {
	hw, _, _ := user.NewProc("GetForegroundWindow").Call()
	var pid uint32
	user.NewProc("GetWindowThreadProcessId").Call(hw, ptr(&pid))
	return pid
}
func isAC(pid uint32) bool {
	if pid == 0 {
		return false
	}
	h, _, _ := k32.NewProc("OpenProcess").Call(0x1000, 0, uintptr(pid))
	if h == 0 {
		return false
	}
	defer k32.NewProc("CloseHandle").Call(h)
	b := make([]uint16, 32768)
	n := uint32(len(b))
	r, _, _ := k32.NewProc("QueryFullProcessImageNameW").Call(h, 0, ptr(&b[0]), ptr(&n))
	if r == 0 {
		return false
	}
	name := strings.ToLower(filepath.Base(syscall.UTF16ToString(b[:n])))
	return name == "acs.exe" || name == "acs_x86.exe"
}
func keyDown(k uintptr) bool {
	r, _, _ := user.NewProc("GetAsyncKeyState").Call(k)
	return r&0x8000 != 0
}
func toggle(pid uint32, key uintptr, beforePress func()) error {
	for i := 0; i < 80; i++ {
		if foregroundPID() != pid {
			return errors.New("Assetto Corsa must remain foreground")
		}
		if !keyDown(0x11) && !keyDown(0x10) && !keyDown(0x12) && !keyDown(key) {
			p := user.NewProc("keybd_event")
			mapKey := user.NewProc("MapVirtualKeyW")
			// AC can poll DirectInput state instead of reacting to instantaneous key events.
			// Hold Ctrl separately and include hardware scan codes for both keys.
			ctrlScan, _, _ := mapKey.Call(0xA2, 0)
			keyScan, _, _ := mapKey.Call(key, 4)
			if keyScan == 0 {
				return errors.New("Cannot map replay key to scan code")
			}
			var ext uintptr
			if keyScan&0xff00 == 0xe000 {
				ext = 1
			}
			keyScan &= 0xff
			p.Call(0xA2, ctrlScan, 0, 0)
			defer p.Call(0xA2, ctrlScan, 2, 0)
			time.Sleep(45 * time.Millisecond)
			if foregroundPID() != pid {
				return errors.New("Assetto Corsa lost focus before replay hotkey")
			}
			if beforePress != nil {
				beforePress()
			}
			p.Call(key, keyScan, ext, 0)
			time.Sleep(100 * time.Millisecond)
			p.Call(key, keyScan, ext|2, 0)
			time.Sleep(30 * time.Millisecond)
			return nil
		}
		time.Sleep(10 * time.Millisecond)
	}
	return errors.New("release modifier and replay keys")
}
func marker(path, value string) error {
	tmp := path + ".tmp"
	if e := os.WriteFile(tmp, []byte(value), 0600); e != nil {
		return e
	}
	return os.Rename(tmp, path)
}
func exists(path string) bool { _, e := os.Stat(path); return e == nil }
func qpc100() uint64 {
	var count, freq int64
	k32.NewProc("QueryPerformanceCounter").Call(ptr(&count))
	k32.NewProc("QueryPerformanceFrequency").Call(ptr(&freq))
	if freq <= 0 {
		return 0
	}
	return uint64(count/freq)*10000000 + uint64(count%freq)*10000000/uint64(freq)
}
func runCapture(args []string) (err error) {
	if len(args) < 2 || len(args) > 3 {
		return errors.New("capture: prefix duration [replayKey]")
	}
	prefix := args[0]
	seconds, e := strconv.ParseFloat(args[1], 64)
	if e != nil || seconds < 0.1 || seconds > 180 {
		return errors.New("invalid duration")
	}
	defer func() {
		if err != nil {
			_ = marker(prefix+".error", err.Error())
		}
	}()
	pid := uint32(os.Getppid())
	if !isAC(pid) {
		pid = foregroundPID()
	}
	if !isAC(pid) {
		return errors.New("could not identify acs.exe; no audio captured")
	}
	key, keyErr := parseReplayKey(args[2:])
	// A disabled/unmapped keyboard shortcut does not prevent CSP-command capture.
	fmt.Printf("WASAPI target pid=%d replayKey=%d keyError=%v\n", pid, key, keyErr)
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	r, _, _ := ole.NewProc("CoInitializeEx").Call(0, 0)
	if e = hr(r, "CoInitializeEx"); e != nil {
		return e
	}
	defer ole.NewProc("CoUninitialize").Call()
	client, e := activate(pid)
	if e != nil {
		return e
	}
	defer release(client)
	// 16-bit stereo PCM, 44.1 kHz, same format as the Microsoft process-loopback sample.
	var wave [18]byte
	le.PutUint16(wave[0:2], 1)
	le.PutUint16(wave[2:4], 2)
	le.PutUint32(wave[4:8], sampleRate)
	le.PutUint32(wave[8:12], sampleRate*block)
	le.PutUint16(wave[12:14], block)
	le.PutUint16(wave[14:16], 16)
	if e = hr(method(client, 3, 0, 0x80060000, 0, 0, ptr(&wave), 0), "IAudioClient.Initialize"); e != nil {
		return e
	}
	event, _, _ := k32.NewProc("CreateEventW").Call(0, 0, 0, 0)
	if event == 0 {
		return errors.New("CreateEvent failed")
	}
	defer k32.NewProc("CloseHandle").Call(event)
	if e = hr(method(client, 13, event), "SetEventHandle"); e != nil {
		return e
	}
	var capture uintptr
	if e = hr(method(client, 14, ptr(&iidCapture), ptr(&capture)), "GetService"); e != nil {
		return e
	}
	defer release(capture)
	if e = hr(method(client, 10), "IAudioClient.Start"); e != nil {
		return e
	}
	defer method(client, 11)
	out, e := os.OpenFile(prefix+".pcm.part", os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if e != nil {
		return e
	}
	defer func() {
		out.Close()
		if err != nil {
			os.Remove(prefix + ".pcm.part")
		}
	}()
	var anchor, playQPC, clockRef uint64
	var written int
	var observedEnd float64
	targetSamples := int(seconds*sampleRate + 0.5)
	// Keep pre-roll and tail; do not truncate at the nominal video duration.
	maxSamples := int((seconds + 26) * sampleRate * 1.2)
	silence := make([]byte, 4096*block)
	var peak, rawPeak, packets, silentPackets, fallbackPackets int
	var capturedSamples int
	var firstPacket = true
	writeZeros := func(n int) error {
		for n > 0 {
			k := min(n, 4096)
			if _, e := out.Write(silence[:k*block]); e != nil {
				return e
			}
			written += k
			n -= k
		}
		return nil
	}
	drain := func() error {
		for {
			var n uint32
			if e := hr(method(capture, 5, ptr(&n)), "GetNextPacketSize"); e != nil {
				return e
			}
			if n == 0 {
				return nil
			}
			var data uintptr
			var count, flags uint32
			var dev, qpc uint64
			if e := hr(method(capture, 3, ptr(&data), ptr(&count), ptr(&flags), ptr(&dev), ptr(&qpc)), "GetBuffer"); e != nil {
				return e
			}
			var failure error
			if anchor != 0 && count > 0 {
				packets++
				capturedSamples += int(count)
				if flags&2 != 0 || data == 0 {
					silentPackets++
				} else {
					raw := unsafe.Slice((*byte)(unsafe.Pointer(data)), int(count)*block)
					rawPeak = maxInt(rawPeak, pcmPeak(raw))
				}
				// The packet timestamps of process-loopback streams are not always
				// reliable. Use QPC only to align the first packet or a real discontinuity;
				// otherwise consume contiguous samples without repeatedly trimming them.
				now := qpc100()
				pos, fallback := packetPosition(anchor, now, qpc, int(count), written, firstPacket, flags)
				// With pre-roll, a silent stream can deliver its first packet late.
				// Use a plausible timestamp (or arrival minus packet duration) to preserve that gap.
				age := int64(now) - int64(qpc)
				validQPC := qpc != 0 && flags&4 == 0 && age >= -1000000 && age <= 2500000
				if firstPacket && fallback {
					if validQPC {
						pos = int((int64(qpc) - int64(anchor)) * sampleRate / 10000000)
					} else {
						pos = int((int64(now)-int64(anchor))*sampleRate/10000000) - int(count)
					}
					pos = maxInt(-int(count), min(pos, maxSamples))
				}
				end := float64(int64(now)-int64(anchor)) / 1e7
				if validQPC {
					end = float64(int64(qpc)-int64(anchor))/1e7 + float64(count)/sampleRate
				}
				if end > observedEnd {
					observedEnd = end
				}
				firstPacket = false
				if fallback {
					fallbackPackets++
				}
				skip := maxInt(0, written-pos)
				if skip < int(count) && written < maxSamples {
					if pos > written {
						failure = writeZeros(min(pos, maxSamples) - written)
					}
					take := min(int(count)-skip, maxSamples-written)
					if failure == nil && take > 0 {
						if flags&2 != 0 || data == 0 {
							failure = writeZeros(take)
						} else {
							b := unsafe.Slice((*byte)(unsafe.Pointer(data+uintptr(skip*block))), take*block)
							peak = maxInt(peak, pcmPeak(b))
							_, failure = out.Write(b)
							if failure == nil {
								written += take
							}
						}
					}
				}
			}
			r := method(capture, 4, uintptr(count))
			if failure != nil {
				return failure
			}
			if e := hr(r, "ReleaseBuffer"); e != nil {
				return e
			}
		}
	}
	// Start collecting before the play request, while the initial view is paused.
	anchor = qpc100()
	if anchor == 0 {
		return errors.New("QPC unavailable")
	}
	if e = marker(prefix+".ready", "ready"); e != nil {
		return e
	}
	readyAt := time.Now()
	var started time.Time
	var stopAt time.Time
	var pauseRequested bool
	for {
		if e = drain(); e != nil {
			return e
		}
		if playQPC == 0 {
			if clockRef == 0 && exists(prefix+".clock") {
				clockRef = qpc100()
				if e = marker(prefix+".clockreply", strconv.FormatUint(clockRef, 10)); e != nil {
					return e
				}
			}
			if exists(prefix + ".stop") {
				return errors.New("cancelled before playback")
			}
			if command, readErr := os.ReadFile(prefix + ".go"); readErr == nil && (string(command) == "go" || string(command) == "external") {
				if string(command) == "external" {
					playQPC = qpc100()
				} else {
					if keyErr != nil {
						return keyErr
					}
					if e = toggle(pid, key, func() { playQPC = qpc100() }); e != nil {
						return e
					}
				}
				started = time.Now()
				if e = marker(prefix+".started", "started"); e != nil {
					return e
				}
			} else if time.Since(readyAt) > 20*time.Second {
				return errors.New("waiting for playback timed out")
			}
		}
		if playQPC != 0 && stopAt.IsZero() {
			if b, e := os.ReadFile(prefix + ".stop"); e == nil {
				pauseRequested = strings.TrimSpace(string(b)) == "pause" || strings.TrimSpace(string(b)) == "cancel"
				stopAt = time.Now()
				if pauseRequested {
					if keyErr != nil {
						return keyErr
					}
					if e = toggle(pid, key, nil); e != nil {
						return e
					}
				}
			} else if time.Since(started) > time.Duration((seconds+3)*float64(time.Second)) {
				return errors.New("Lua stop signal missing; pause replay manually")
			}
		}
		if !stopAt.IsZero() && time.Since(stopAt) > 120*time.Millisecond {
			break
		}
		time.Sleep(4 * time.Millisecond)
	}
	// Align the captured samples to the actual replay clock before publishing PCM.
	// Keep the original raw data until the new aligned file has been written.
	if e = out.Close(); e != nil {
		return e
	}
	raw, e := os.ReadFile(prefix + ".pcm.part")
	if e != nil {
		return e
	}
	meta, _ := os.ReadFile(prefix + ".sync")
	window := replayWindow(string(meta), anchor, clockRef, playQPC, seconds)
	rate := measuredRate(written, observedEnd)
	aligned, valid := alignPCM(raw, targetSamples, window, rate)
	peak = pcmPeak(aligned)
	stats := fmt.Sprintf("pid=%d packets=%d silentPackets=%d capturedSamples=%d writtenBeforePad=%d samples=%d rawPeak=%d peak=%d timestampFallbacks=%d %s", pid, packets, silentPackets, capturedSamples, valid, targetSamples, rawPeak, peak, fallbackPackets, syncDescription(window, rate, written, targetSamples, observedEnd))
	if e = marker(prefix+".stats", stats); e != nil {
		return e
	}
	if e = os.WriteFile(prefix+".pcm.part", aligned, 0600); e != nil {
		return e
	}
	if e = os.Rename(prefix+".pcm.part", prefix+".pcm"); e != nil {
		return e
	}
	return marker(prefix+".done", strconv.Itoa(targetSamples))
}

func runPause(args []string) error {
	pid := foregroundPID()
	if !isAC(pid) {
		return errors.New("Assetto Corsa must remain foreground")
	}
	key, e := parseReplayKey(args)
	if e != nil {
		return e
	}
	return toggle(pid, key, nil)
}
