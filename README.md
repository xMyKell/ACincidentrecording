# AC Incident Recorder

An in-game Lua app for **Assetto Corsa** that turns saved replays into MP4 clips for Low Fuel Motorsport (LFM) incident reports.

The app scans replays for possible contact between cars. It records both drivers from Chase 2 and the third built-in F6 camera, then combines the views into one video. You can add extra drivers or an overhead view.

## Requirements

- Assetto Corsa with Custom Shaders Patch (target version **0.2.11**)
- **Windows 11 x64** recommended for game audio capture. On Windows 10, use silent mode if audio capture is unavailable.
- Windows Media Foundation. Windows N editions need the [Media Feature Pack](https://support.microsoft.com/en-us/windows/experience/platform-variants/media-feature-pack-for-windows-n).
- Several GB of free disk space for temporary frames and audio

## Install and record

1. Copy the `ACIncidentRecorder` folder into `assettocorsa/apps/lua/`. Keep `ACIRCapture.exe` next to the Lua file.
2. Open a saved replay and launch **AC Incident Recorder** from the in-game app sidebar.
3. Select an incident in **Incidents** or pause manually at the desired moment. If automatic scanning fails, click **Choose replay** and select the same `.acreplay` file.
4. In **Drivers**, check who is reporting whom and confirm the session type. Preview the F6 views in **Cameras**.
5. Set the clip length, quality and audio in **Recording**. Check **HUD & files** for HUD options and the output folder.
6. Pause at the incident, follow the HUD prompt and click **Start recording**. Keep the game in focus until export finishes.

Example filename: `Kell_vs_Gicquel_race_lap3_zolder_mx5.mp4`

Race clips use only the **reporting driver's lap**. Qualifying clips always use `lap0`.

## Temporary files

The app saves temporary video frames and audio in the same folder as the final MP4. The default is `assettocorsa/apps/lua/ACIncidentRecorder/recordings/`. To open the current folder, go to **HUD & files → Open recordings folder**.

The app automatically deletes temporary files after a successful export. If encoding fails, it keeps the source files so you can retry.

## What does ACIRCapture.exe do?

Lua captures the frames. This Go helper records game audio through WASAPI, sends the configured replay play/pause shortcut and encodes H.264 video with optional AAC audio. It works locally, without microphone access or uploads.

No OBS, FFmpeg or Go installation is needed to record. To build the helper yourself, see the [source code](mf/) and run [build.cmd](build.cmd) with Go installed.
