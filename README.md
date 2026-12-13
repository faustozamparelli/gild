<p align="center">
  <img src="Resources/logo-artwork.png" width="128" alt="Gild logo" />
</p>

<h1 align="center">Gild</h1>

<p align="center">
  <strong>A fast, free, native macOS screen &amp; camera recorder and editor for YouTube videos, demos, and walkthroughs.</strong>
</p>

<p align="center">
  ScreenCaptureKit &middot; AVFoundation &middot; Core Image &amp; Metal &middot; SwiftUI/AppKit &middot; macOS 15+
</p>

---

If you like the polished look of **Screen Studio** or came across **OpenScreen** (whose original repository was archived) and want a fast, native macOS alternative — built from scratch with Apple frameworks, no Electron, no subscriptions, and no watermarks — **Gild** (working code name Ciak) is my take on it.

One borderless window handles recording, cutting, layouts, auto-zoom, on-device transcription, captions, and hardware MP4 export. Zero image processing happens while recording, so your Mac stays cool and frames stay smooth.

## Who it's for

- **Indie developers & founders** recording product demos, changelogs, and launch videos.
- **YouTube creators & educators** making coding tutorials, walkthroughs, and talking-head explainers who want to go from recording to a clean 1080p MP4 in minutes without opening a heavy NLE.
- **Anyone on macOS 15+** who wants a lightweight, offline-first alternative that feels native in pure white Light Mode and pure black Dark Mode.

## Features

- **One-window multi-take recording**: Record **Face**, **Face + Screen**, or **Screen** (a full display or a single window) with camera, microphone, and system audio synced on one host clock. Every **Stop** drops the finished clip straight onto the timeline; **Discard last** removes bad takes immediately.
- **Clean display capture toggles**: Excludes Gild's own window by default, with toggles to show or hide/crop the **macOS menu bar (and MacBook notch strip)**, **Dock &amp; ⌘Tab switcher**, **Notifications**, **Control Center &amp; Spotlight**, and **mouse cursor**.
- **Calm, click-driven Auto-Zoom &amp; pan**: Records lightweight cursor telemetry alongside screen clips (no Accessibility permission needed; never active in Face-only mode). Smoothly zooms onto clicks with **Subtle / Medium / Strong** depth and two motion modes — **Steady** (locks calmly onto clicks so waving your mouse while talking never shakes the screen) and **Follow** (deadzone panning with automatic pullback on rapid sweeps) — and can be toggled on or off **per clip** after recording.
- **9 GPU-composited layouts &amp; studio look**: `Face`, `Face framed`, `Screen`, `Screen + face` (bubble), `Screen + card` (16:9 PiP), `Side by side`, `Face + screen`, `Split 50/50`, and `Face + screen PiP` — with gradients, solid colors, custom background photos, padding, rounded corners, directional studio drop shadows, persistent camera flip, and a live preview that matches the exported MP4 frame for frame.
- **On-device transcripts, silence cutting &amp; burned-in captions**: Transcribes finished clips locally in the background using Parakeet TDT 0.6B v3 (via FluidAudio, English and Italian, no cloud uploads). The hideable transcript panel follows the currently playing clip and word, detects pauses and fillers for one-click cutting, and toggles **burned-in on-screen captions** in both preview and export.
- **Fast keyboard-first editing**: Trim the clip under the playhead even when nothing is selected, `Shift`-click ranges or `⌘`-click clips for batch speed/layout/auto-zoom edits, adjust speed (`1×` to `2×`, pitch preserved), and undo non-destructively.
- **Hardware MP4 export**: Exports `1920×1080` 30 fps H.264 High or HEVC with AAC 48 kHz stereo audio and `faststart`.

## What's intentionally left out

Gild is opinionated so it stays fast, readable, and easy to use:

- **No full NLE timeline**: No multi-track B-roll stacking, keyframe curves, transitions pack, or color grading — reach for DaVinci Resolve or Final Cut Pro when a video needs that.
- **No Electron, accounts, cloud sync, or subscriptions**: Everything runs locally on your Mac using native Apple frameworks.
- **No heavy effects during capture**: Raw tracks write straight to disk while recording; backgrounds, shadows, layouts, auto-zoom, and captions run on the GPU during preview and export.
- **macOS only**: Built directly on `ScreenCaptureKit`, `AVFoundation`, `Core Image`, and `Metal` for macOS 15+.

## Keyboard shortcuts

| Key | Action |
| --- | --- |
| `Space` | Play / Pause |
| `S` | Split clip at playhead |
| `Q` / `[` | Trim start of clip under playhead |
| `W` / `]` | Trim end of clip under playhead |
| `←` / `→` | Step 1 frame (`Shift` + `←`/`→` for ±1 s) |
| `J` / `K` / `L` | Jump −2 s / Pause / Jump +2 s |
| `T` | Show / hide transcript panel |
| `C` | Toggle on-screen captions |
| `V` | Switch edited video / live camera preview |
| `Shift + Click` / `⌘ + Click` | Select clip range / toggle clip in selection |
| `⌘A` / `Esc` | Select all clips / clear selection |
| `Delete` | Delete selected clip(s) |
| `⌘Z` | Undo |
| `⌘⇧R` | Record / Stop |

## Build and run

Requires macOS 15+ and only the Apple Command Line Tools (Swift 6) — no Xcode project or third-party GUI frameworks needed.

```sh
scripts/build.sh   # release build, assembles and signs build/Gild.app
scripts/run.sh     # builds, then opens the app
```

The app is signed with the local identity `"Ciak Local Signing"` and bundle id `dev.ciak.Ciak` so macOS screen, camera, and microphone permissions persist across rebuilds. Launch it through `open` (running the raw binary directly from a shell fails with a screen capture permission error).

## Contributing

Pull requests, bug reports, and ideas are welcome — Gild is free to use and built in the open. If you want to propose a larger change or new capability, open an issue first so we can keep the app fast, native, and focused.

## Under the hood

### How recordings are stored

Each project lives in `~/Library/Application Support/Ciak/Projects/<uuid>/` with `project.json`, `clips/clip-0001.mov`, `clips/clip-0002.mov`, ..., plus optional `transcripts/<clip>.json` and `cursor/<clip>.json` sidecars. Each **Stop** ends a clip. A clip is one QuickTime movie with one track per source in the order listed in `tracks` (screen, camera, system audio, microphone), all sharing the host clock so they start and end together.

Edits never touch the recorded movies. Each entry in `clips` plays `trimIn..trimOut` minus `cuts` at `speed`, with optional `layoutOverride` and `autoZoomOverride`; splitting creates two entries referencing the same file. Deleting an entry in the editor keeps its file for undo; files are removed on **Discard last** or after a successful export (a failed export keeps them). New fields decode with defaults, so older `project.json` files continue to open.

### Transcripts

Finished clips are transcribed locally in the background (pausing while recording so capture stays light) using Parakeet TDT 0.6B v3 via FluidAudio (English and Italian) from the microphone track. Sidecars store word timestamps, confidence, full text, guessed language, and a loudness envelope used to distinguish real silences from noisy gaps. The model is read from `~/Library/Application Support/FluidAudio/Models/parakeet-tdt-0.6b-v3` (shared with other FluidAudio apps); if missing, the transcript panel offers a one-click download (~600 MB), never downloading automatically.

### Checks

Self-tests never record your real screen — they open a small green window with a running counter and record that window (plus camera and mic). Add `--projects-root=<folder>` to isolate test projects and `selftest.log` from real projects:

- `open -n build/Gild.app --args --selftest 6` (`--selftest-mode=face|screen`) — headless capture engine check.
- `open -n build/Gild.app --args --selftest-export --selftest-out=<folder>` — records two clips, checks undo/discard/trims, splits/cuts/speeds/layouts, exports `export.mp4`, verifies duration, and saves sample frames.
- `open -n build/Gild.app --args --selftest-visual --selftest-out=<folder>` — verifies multi-select, shortcuts, auto-zoom, capture options, menu-bar crop, camera flip, and saves Light/Dark window screenshots plus rendered layout and zoom frames.
- `open -n build/Gild.app --args --selftest-ui --selftest-out=<folder>` — measures idle/recording/playback CPU & memory and H.264/HEVC export speed.
- `open -n build/Gild.app --args --selftest-transcript=<audio file>` (`--transcript-debug` to view panel) — tests on-device transcription.

### Code layout

- `Sources/Ciak/App` — app entry, recorder state, editor state (selection, edits, undo, shortcuts, export), self-tests
- `Sources/Ciak/Model` — project, clip, video style, and persistence
- `Sources/Ciak/Capture` — capture sources, screen visibility & menu-bar crop, recording engine, cursor tracker
- `Sources/Ciak/Render` — edited composition, Core Image/Metal compositor (shared by preview and export), auto-zoom solver, captions, thumbnails, preview player, exporter
- `Sources/Ciak/UI` — borderless theme/window chrome, top bar, preview, timeline, inspector
- `Sources/Ciak/Transcript` — on-device transcription, silence/filler analysis, transcript panel

## License

Copyright (c) 2026 Fausto Zamparelli. All rights reserved. See [LICENSE](LICENSE).
