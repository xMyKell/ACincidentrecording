# AC Incident Recorder

An in-game Lua app for **Assetto Corsa** that turns saved replays into MP4 clips for Low Fuel Motorsport (LFM) incident reports.

The app scans replays for possible contact between cars. It records both drivers from Chase 2 and the standard F1 cockpit camera, then combines the views into one video. You can add extra drivers or an overhead view.

## Requirements

- Assetto Corsa with Custom Shaders Patch (target version **0.2.11**)
- **Windows 11 x64** recommended for game audio capture. On Windows 10, use silent mode if audio capture is unavailable.
- Windows Media Foundation. Windows N editions need the [Media Feature Pack](https://support.microsoft.com/en-us/windows/experience/platform-variants/media-feature-pack-for-windows-n).
- Several GB of free disk space for temporary frames and audio

## One-time setup for visible hands and steering wheel

1. In **Content Manager → Settings → Assetto Corsa → Video**, save your usual driving preset.
2. In **View & UI**, uncheck **Hide driver arms** and **Hide steering wheel**. Return to **Video** and save a separate preset named **LFM Replay**.
3. Restore your usual driving preset. Enable **Presets per mode**, add a **Replay** rule and set **Video settings** to **LFM Replay**.

Content Manager applies the preset before loading each replay and restores your driving settings when you exit. If AC is already running, close it and reopen the replay from Content Manager. Preview both drivers in **Cameras** before recording.

## Install and record

1. Copy the `ACIncidentRecorder` folder into `assettocorsa/apps/lua/`. Keep `ACIRCapture.exe` next to the Lua file. Or drag and drop .zip into Content Manager
2. Open a saved replay and launch **AC Incident Recorder** from the in-game app sidebar.
3. Select an incident in **Incidents** or pause manually at the desired moment. If automatic scanning fails, click **Choose replay** and select the same `.acreplay` file.
4. In **Drivers**, check who is reporting whom and confirm the session type. Preview the F1 cockpit views in **Cameras**.
5. Set the clip length, quality and audio in **Recording**. Check **HUD & files** for HUD options and the output folder.
6. Pause at the incident, follow the HUD prompt and click **Start recording**. Keep the game in focus until export finishes.

Example filename: `xxx_vs_xxxx_race_lap3_zolder_mx5_346067.mp4`

Race clips use only the **reporting driver's lap**. Qualifying clips always use `lap0`. The final number is the LFM session ID from the replay server name. If unavailable, it is omitted. Duplicate names get a counter before the ID, e.g. `_mx5_2_346067.mp4`.

In **Cameras**, enable **Temporary cockpit override** to adjust seat distance, height, pitch and field of view. Select a driver to preview changes live. The recorder remembers the toggle and all four sliders across replays. It restores your original driving view after the preview or recording.

## Temporary files

The app saves temporary video frames and audio in the same folder as the final MP4. The default is `assettocorsa/apps/lua/ACIncidentRecorder/recordings/`. To open the current folder, go to **HUD & files → Open recordings folder**.

Temporary files are deleted after export, cancellation or failure. If encoding fails, record the clip again. Use **Stop & save partial clip** to keep a shorter MP4.

## What does ACIRCapture.exe do?

Lua captures the frames. This Go helper records game audio through WASAPI, sends the configured replay play/pause shortcut and encodes H.264 video with optional AAC audio. It works locally, without microphone access or uploads.

No OBS, FFmpeg or Go installation is needed to record. To build the helper yourself, see the [source code](mf/) and run [build.cmd](build.cmd) with Go installed.
