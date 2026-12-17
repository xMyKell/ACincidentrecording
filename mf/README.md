# ACIRCapture.exe

AC Incident Recorder v0.9.2 uses this Windows x64 helper for game audio, replay control and MP4 encoding. It is written in Go. The [Lua app](../ACIncidentRecorder/ACIncidentRecorder.lua) captures JPEG frames through CSP and starts the helper when needed.

## What runs on your PC

- **capture** records audio from the Assetto Corsa process tree through Windows WASAPI process loopback. It writes temporary PCM audio and timing data for each camera view. It does not open the microphone.
- **pause** lets the app recover replay control. Both capture and pause can simulate Ctrl plus the configured replay key. The helper checks that Assetto Corsa is in the foreground before sending the shortcut.
- **encode** reads the saved frames and optional audio, synchronizes the tracks and uses Windows Media Foundation to write an H.264 MP4 with AAC audio when available.

The helper works locally. It does not upload recordings or contact a server.

## Build from source

On Windows x64 with Go installed, run [build.cmd](../build.cmd) from the repository root. It runs the tests and builds ACIncidentRecorder/ACIRCapture.exe, replacing any existing copy there. Use a separate checkout if you want to keep the original binary. No external Go modules or FFmpeg installation are required.

The v0.9.2 release was built with Go 1.27.5. Its ACIRCapture.exe SHA-256 is

    60dd32190f7854ee4d3f0ad7a9d6debc0b1d49755d2b75fda9220ed8942880cc

This checksum identifies the distributed binary. A local build can differ because Go embeds the package path and toolchain information.

## Source map

| File | Purpose |
| --- | --- |
| [main.go](main.go) | Decode requests from Lua and select the operation |
| [capture_windows.go](capture_windows.go) | Capture process audio and send replay shortcuts |
| [sync.go](sync.go) and [timing.go](timing.go) | Align audio samples with replay timing |
| [encode_windows.go](encode_windows.go) | Read frames and audio and assemble the output |
| [media_windows.go](media_windows.go) and [ids_windows.go](ids_windows.go) | Call the Windows Media Foundation APIs |
