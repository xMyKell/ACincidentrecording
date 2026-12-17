package main

import (
	"fmt"
	"runtime"
	"syscall"
	"unsafe"
)

var plat = syscall.NewLazyDLL("mfplat.dll")
var readWrite = syscall.NewLazyDLL("mfreadwrite.dll")

func check(result uintptr, label string) {
	if e := hr(result, label); e != nil {
		panic(e)
	}
}
func invoke(d *syscall.LazyDLL, name string, args ...uintptr) {
	p := d.NewProc(name)
	if e := p.Find(); e != nil {
		panic(e)
	}
	r, _, _ := p.Call(args...)
	check(r, name)
}
func object(create func(uintptr)) uintptr {
	var v uintptr
	var pin runtime.Pinner
	pin.Pin(&v)
	defer pin.Unpin()
	create(ptr(&v))
	if v == 0 {
		panic("null COM object")
	}
	return v
}
func uintAttr(t uintptr, k *syscall.GUID, v int) {
	check(method(t, 21, ptr(k), uintptr(v)), "SetUINT32")
}
func pair(t uintptr, k *syscall.GUID, a, b int) {
	check(method(t, 22, ptr(k), uintptr(a)<<32|uintptr(b)), "SetUINT64")
}
func guidAttr(t uintptr, k, v *syscall.GUID) {
	var pin runtime.Pinner
	pin.Pin(v)
	defer pin.Unpin()
	check(method(t, 24, ptr(k), ptr(v)), "SetGUID")
}

type stream struct{ writer, id uintptr }

func addStream(writer uintptr, audio bool, w, h, fps, bps int) stream {
	var id uint32
	var pin runtime.Pinner
	pin.Pin(&id)
	defer pin.Unpin()
	for _, out := range []bool{true, false} {
		t := object(func(p uintptr) { invoke(plat, "MFCreateMediaType", p) })
		defer release(t)
		if audio {
			guidAttr(t, &MF_MT_MAJOR_TYPE, &MFMediaType_Audio)
			format := MFMediaType_Audio
			format.Data1 = 1
			if out {
				format.Data1 = 0x1610
			}
			guidAttr(t, &MF_MT_SUBTYPE, &format)
			uintAttr(t, &MF_MT_AUDIO_NUM_CHANNELS, 2)
			uintAttr(t, &MF_MT_AUDIO_SAMPLES_PER_SECOND, sampleRate)
			uintAttr(t, &MF_MT_AUDIO_BITS_PER_SAMPLE, 16)
			if out {
				uintAttr(t, &MF_MT_AUDIO_AVG_BYTES_PER_SECOND, 20000)
			} else {
				uintAttr(t, &MF_MT_AUDIO_BLOCK_ALIGNMENT, block)
				uintAttr(t, &MF_MT_AUDIO_AVG_BYTES_PER_SECOND, sampleRate*block)
			}
		} else {
			guidAttr(t, &MF_MT_MAJOR_TYPE, &MFMediaType_Video)
			format := MFMediaType_Video
			format.Data1 = 0x3231564e // NV12
			if out {
				format.Data1 = 0x34363248
			} // H264
			guidAttr(t, &MF_MT_SUBTYPE, &format)
			pair(t, &MF_MT_FRAME_SIZE, w, h)
			pair(t, &MF_MT_FRAME_RATE, fps, 1)
			pair(t, &MF_MT_PIXEL_ASPECT_RATIO, 1, 1)
			uintAttr(t, &MF_MT_INTERLACE_MODE, 2)
			if out {
				uintAttr(t, &MF_MT_AVG_BITRATE, bps)
			}
		}
		label := "H.264"
		if audio {
			label = "AAC"
		}
		if out {
			check(method(writer, 3, t, ptr(&id)), "AddStream "+label)
		} else {
			check(method(writer, 4, uintptr(id), t, 0), "SetInputMediaType "+label)
		}
	}
	return stream{writer, uintptr(id)}
}
func (s stream) write(data []byte, start, end int64) {
	n := uintptr(len(data))
	buf := object(func(p uintptr) { invoke(plat, "MFCreateMemoryBuffer", n, p) })
	defer release(buf)
	var addr uintptr
	var pin runtime.Pinner
	pin.Pin(&addr)
	defer pin.Unpin()
	check(method(buf, 3, ptr(&addr), 0, 0), "Lock")
	copy(unsafe.Slice((*byte)(unsafe.Pointer(addr)), len(data)), data)
	check(method(buf, 4), "Unlock")
	check(method(buf, 6, n), "SetCurrentLength")
	sample := object(func(p uintptr) { invoke(plat, "MFCreateSample", p) })
	defer release(sample)
	check(method(sample, 42, buf), "AddBuffer")
	check(method(sample, 36, uintptr(start)), "SetSampleTime")
	check(method(sample, 38, uintptr(end-start)), "SetSampleDuration")
	check(method(s.writer, 6, s.id, sample), "WriteSample")
}
func encodeFile(c config, tmp string, hw bool) (err error) {
	defer func() {
		if e := recover(); e != nil {
			err = fmt.Errorf("Media Foundation: %v", e)
		}
	}()
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	invoke(ole, "CoInitializeEx", 0, 0)
	defer ole.NewProc("CoUninitialize").Call()
	invoke(plat, "MFStartup", 0x20070, 0)
	defer plat.NewProc("MFShutdown").Call()
	attrs := object(func(p uintptr) { invoke(plat, "MFCreateAttributes", p, 1) })
	defer release(attrs)
	if hw {
		uintAttr(attrs, &MF_READWRITE_ENABLE_HARDWARE_TRANSFORMS, 1)
	}
	path, e := syscall.UTF16PtrFromString(tmp)
	if e != nil {
		return e
	}
	var pin runtime.Pinner
	pin.Pin(path)
	defer pin.Unpin()
	writer := object(func(p uintptr) { invoke(readWrite, "MFCreateSinkWriterFromURL", ptr(path), 0, attrs, p) })
	defer release(writer)
	v := addStream(writer, false, c.width, c.height, c.fps, c.bps)
	var a stream
	if c.audio != "-" {
		a = addStream(writer, true, 0, 0, 0, 0)
	}
	check(method(writer, 5), "BeginWriting")
	if err = c.feed(v, a); err != nil {
		return err
	}
	check(method(writer, 11), "Finalize")
	return nil
}
