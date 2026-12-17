package main

import (
	"bufio"
	"bytes"
	"encoding/binary"
	"fmt"
	"image"
	"image/jpeg"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

const sampleRate = 44100
const block = 4

var le = binary.LittleEndian

func maxInt(a, b int) int { return max(a, b) }

type config struct {
	src, dest, audio                        string
	width, height, fps, n, pass, delay, bps int
}

func runEncode(args []string) error {
	if len(args) != 10 {
		return fmt.Errorf("encode: frames target audio width height fps count pass delay quality")
	}
	c := config{src: args[0], dest: args[1], audio: args[2]}
	if !strings.EqualFold(filepath.Ext(c.dest), ".mp4") {
		return fmt.Errorf("expected MP4 target")
	}
	var quality int
	for i, p := range []*int{&c.width, &c.height, &c.fps, &c.n, &c.pass, &c.delay, &quality} {
		v, e := strconv.Atoi(args[3+i])
		if e != nil {
			return e
		}
		*p = v
	}
	if c.width < 16 || c.height < 16 || c.width > 8192 || c.height > 8192 || c.width*c.height > 16777216 || c.fps < 15 || c.fps > 60 || c.n < 1 || c.n > 180*c.fps || c.pass < 1 || c.pass > 180*c.fps || c.delay < -500 || c.delay > 500 || quality < 1 || quality > 3 {
		return fmt.Errorf("invalid video parameters")
	}
	c.width += c.width % 2
	c.height += c.height % 2
	c.bps = min(50000000, max(1000000, c.width*c.height*(c.fps+30)*[]int{0, 4, 7, 11}[quality]/100))
	if _, e := os.Stat(c.dest); !os.IsNotExist(e) {
		return fmt.Errorf("destination exists or unavailable")
	}
	tmp, e := os.CreateTemp(filepath.Dir(c.dest), ".acir-*.mp4")
	if e != nil {
		return e
	}
	path := tmp.Name()
	tmp.Close()
	defer os.Remove(path)
	if e = encodeFile(c, path, true); e != nil {
		fmt.Fprintln(os.Stderr, e)
		if e = encodeFile(c, path, false); e != nil {
			return e
		}
	}
	st, e := os.Stat(path)
	if e != nil || st.Size() < 256 {
		return fmt.Errorf("empty MP4")
	}
	src, e := syscall.UTF16PtrFromString(path)
	if e != nil {
		return e
	}
	dst, e := syscall.UTF16PtrFromString(c.dest)
	if e != nil {
		return e
	}
	for attempt := 0; attempt < 6; attempt++ {
		e = syscall.MoveFile(src, dst)
		if e == nil {
			return nil
		}
		if e != syscall.Errno(32) && e != syscall.Errno(5) {
			break
		}
		time.Sleep(time.Duration(attempt+1) * 150 * time.Millisecond)
	}
	return e
}
func ticks(i, rate int) int64 { return int64(i) * 10000000 / int64(rate) }
func (c config) feed(video, audio stream) error {
	f, e := os.Open(c.src)
	if e != nil {
		return e
	}
	defer f.Close()
	r := bufio.NewReaderSize(f, 512*1024)
	var tag [8]byte
	if _, e = io.ReadFull(r, tag[:]); e != nil || string(tag[:]) != "ACIRJPG1" {
		return fmt.Errorf("invalid frame stream")
	}
	var raw, pcm []byte
	pixels := make([]byte, c.width*c.height*3/2)
	for i := 0; i < c.n; i++ {
		if i%c.fps == 0 {
			fmt.Printf("FRAME %d\n", i)
		}
		var size uint32
		if e = binary.Read(r, le, &size); e != nil {
			return e
		}
		if size > 64<<20 || size == 0 && i == 0 {
			return fmt.Errorf("invalid frame %d", i)
		}
		if size != 0 {
			if cap(raw) < int(size) {
				raw = make([]byte, size)
			}
			raw = raw[:size]
			if _, e = io.ReadFull(r, raw); e != nil {
				return e
			}
			info, e := jpeg.DecodeConfig(bytes.NewReader(raw))
			if e != nil {
				return e
			}
			if info.Width+(info.Width%2) != c.width || info.Height+(info.Height%2) != c.height {
				return fmt.Errorf("resolution changed")
			}
			img, e := jpeg.Decode(bytes.NewReader(raw))
			if e != nil {
				return e
			}
			y, ok := img.(*image.YCbCr)
			if !ok {
				return fmt.Errorf("unsupported JPEG color model")
			}
			nv12(y, pixels, c.width, c.height)
		}
		video.write(pixels, ticks(i, c.fps), ticks(i+1, c.fps))
		if audio.writer != 0 {
			start, end := i*sampleRate/c.fps, (i+1)*sampleRate/c.fps
			first := i / c.pass * c.pass
			if i == first {
				length := (min(c.n, first+c.pass)*sampleRate/c.fps - start) * block
				pcm = make([]byte, length)
				name := fmt.Sprintf("%s.%d.pcm", c.audio, i/c.pass+1)
				input, err := os.Open(name)
				if err == nil {
					shift := c.delay * sampleRate / 1000 * block
					lo, hi := max(0, shift), min(length, length+shift)
					if hi > lo {
						_, err = input.ReadAt(pcm[lo:hi], int64(lo-shift))
					}
					input.Close()
					if err != nil && err != io.EOF {
						return err
					}
				} else if !os.IsNotExist(err) {
					return err
				}
			}
			off := first * sampleRate / c.fps
			audio.write(pcm[(start-off)*block:(end-off)*block], ticks(start, sampleRate), ticks(end, sampleRate))
		}
	}
	return nil
}

// JPEG full-range YCbCr to limited-range NV12. Replicate odd edges.
func nv12(img *image.YCbCr, out []byte, w, h int) {
	var lum, ch [256]byte
	for i := range lum {
		lum[i] = byte(16 + (i*219+127)/255)
		ch[i] = byte(16 + (i*224+127)/255)
	}
	for y := 0; y < h; y++ {
		row := min(y, img.Rect.Dy()-1)
		src := img.Y[row*img.YStride:][:img.Rect.Dx()]
		dst := out[y*w:][:w]
		for x, p := range src {
			dst[x] = lum[p]
		}
		if len(src) < w {
			dst[w-1] = dst[w-2]
		}
		if y%2 == 0 {
			uv := out[w*h+y/2*w:][:w]
			for x := 0; x < w; x += 2 {
				j := img.COffset(x, row)
				uv[x] = ch[img.Cb[j]]
				uv[x+1] = ch[img.Cr[j]]
			}
		}
	}
}
