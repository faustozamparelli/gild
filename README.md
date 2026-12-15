<p align="center">
  <img src="Resources/logo-artwork.png" width="128" alt="Gild logo" />
</p>

<h1 align="center">Gild</h1>

<p align="center">
  <strong>A fast, free, native macOS screen &amp; camera recorder and editor for YouTube videos, demos, and walkthroughs.</strong>
</p>

<p align="center">
  ScreenCaptureKit &middot; AVFoundation &middot; Core Image &amp; Metal &middot; SwiftUI/AppKit &middot; Apple Silicon (macOS 15+)
</p>

---

If you like the polished look of **Screen Studio** or came across **OpenScreen** (whose original repository was archived) and want a fast, native macOS alternative — built from scratch with Apple frameworks, no Electron, and no subscriptions (free to use with a small corner watermark; €5 one-time to remove it) — **Gild** is my take on it.

One borderless window handles recording, cutting, layouts, auto-zoom, on-device transcription, captions, and hardware MP4 export. Zero image processing happens while recording, so your Mac stays cool and frames stay smooth.

## Who it's for

- **Indie developers & founders** recording product demos, changelogs, and launch videos.
- **YouTube creators & educators** making coding tutorials, walkthroughs, and talking-head explainers who want to go from recording to a clean 4K or 1080p MP4 in minutes without opening a heavy NLE.
- **Anyone on macOS 15+** who wants a lightweight, offline-first alternative that feels native in pure white Light Mode and pure black Dark Mode.

## Features

- **One-window multi-take recording**: Record **Face**, **Face + Screen**, or **Screen** (a full display, a single window, or an **area** you drag out on screen with `⌃⌥⌘A` from the app you want to record) with camera, microphone, and system audio synced on one host clock. An optional **3-second countdown** (with a beep each second) gives you time to get ready. Every **Stop** drops the finished clip straight onto the timeline; **Discard last** removes bad takes immediately.
- **Projects that pick up where you left off**: Every change saves itself (`⌘S` saves on demand) and Gild reopens the project you had open. The **Projects** screen (`⌘O`, or the folder button) shows every project with a thumbnail, lets you open, rename or delete them, and sets the folder where all projects live. Exporting keeps the project; the export bar offers **Delete Project**, which removes its clips, transcripts and edits without leaving anything behind (the exported video stays).
- **Text on the video**: `⌘T` (or **Add** in the Text panel) puts words over the video at the playhead: type them, pick a look (shadow, dark box or light box), size, length, and place them with the 3×3 grid or by dragging them in the preview. Each text belongs to its clip, so it moves with it, and a cut removes the text with the cut part. Texts fade in and out and appear the same in the preview and the export.
- **Recording and export quality**: The screen is recorded at the display's full Retina resolution (up to 3840 px on the longest side), so auto-zoom enlarges real pixels instead of a downscaled copy; when it's shrunk into the frame, a Lanczos filter keeps small text from turning jagged. Export at **4K** (default) or 1080p.
- **Per-clip layout**: Select clips and pick a layout in **Look** to change only those clips (say, Screen for one clip and Screen + face for the next, even if both recorded the camera); with nothing selected the grid sets the project's layout, and **Use project layout** puts selected clips back on it.
- **Per-clip audio**: Select clips to turn their microphone or Mac audio off just for them (a muted clip shows a speaker badge); with nothing selected, the project's levels each have a slider and an on/off switch.
- **Import outside videos**: Drop a video recorded with another app onto the window and it joins the end of the timeline as a screen clip (copied into the project without re-encoding), ready for cuts, layouts, transcripts and export.
- **Clean display capture toggles**: Excludes Gild's own window by default, with toggles to show or hide/crop the **macOS menu bar (and MacBook notch strip)**, **Dock &amp; ⌘Tab switcher**, **Notifications**, **Control Center &amp; Spotlight**, and **mouse cursor**.
- **Calm, click-driven Auto-Zoom &amp; pan**: Records lightweight cursor telemetry alongside screen clips (no Accessibility permission needed; never active in Face-only mode). Smoothly zooms onto clicks with **Subtle / Medium / Strong** depth and two motion modes — **Steady** (locks calmly onto clicks so waving your mouse while talking never shakes the screen) and **Follow** (deadzone panning with automatic pullback on rapid sweeps) — on or off for the whole project in Look, or **per clip** (select it and pick On or Off; a clip that differs from the project shows a magnifier badge).
- **8 GPU-composited layouts &amp; studio look**: `Face`, `Face framed`, `Screen`, `Screen + face` (bubble), `Screen + card` (16:9 PiP), `Side by side` and `Split 50/50` (with a swap-sides switch), and `Face + screen PiP` — with 13 rich gradients, 3 clean solids, custom background photos, padding, camera padding (how far the bubble or card sits from the edge), rounded corners, directional studio drop shadows, persistent camera flip, customizable corner watermark (removable with a €5 one-time license), a **Reset** button that puts the whole look back to the defaults, and a live 1080p preview that matches the exported MP4 frame for frame.
- **On-device transcripts, reversible cuts &amp; background-matched captions**: Transcribes finished clips locally in the background using Parakeet TDT 0.6B v3 (via FluidAudio, English and Italian, no cloud uploads). The hideable transcript panel follows the currently playing clip and word, detects pauses and fillers for one-click cutting (with individual inline restore chips so any cut can be reversed in one click), supports inline word editing, and toggles **burned-in on-screen captions** whose active-word highlight automatically matches your background color (plus optional `.srt` sidecar export).
- **Fast keyboard-first editing**: Trim the clip under the playhead (`[` / `]`) even when nothing is selected, `Shift`-click ranges or `⌘`-click clips for batch speed/layout/auto-zoom edits, reorder clips by drag or `⌥←`/`⌥→`, adjust speed (`1×` to `1.75×`, speech pitch preserved, with optional default speed for future clips), and undo/redo non-destructively.
- **Global hotkeys**: Record from any app with shortcuts that work while you're in any other app: `⌃⌥⌘R` to record/stop (or cancel the countdown), `⌃⌥⌘D` to discard an active take, and `⌃⌥⌘A` to drag out an area of the screen and start recording it right away. Hover any button to see its shortcut.
- **Hardware MP4 export**: Exports `3840×2160` (4K) or `1920×1080` at 30 fps, H.264 High or HEVC with AAC 48 kHz stereo audio, `faststart`, and optional `.srt` subtitles.

## Install

Requires **Apple Silicon** and **macOS 15 (Sequoia) or later**.

### Homebrew (recommended)

```sh
brew trust --cask faustozamparelli/tap/gild
brew install --cask faustozamparelli/tap/gild
```

Homebrew asks you to trust casks from third-party taps once; `brew upgrade` then keeps Gild up to date. Gild isn't notarized by Apple yet, so the cask clears macOS's download mark after each install and upgrade: Gild opens straight away, without the *could not verify* warning.

### Direct download

Download `Gild-<version>-macos-arm64.zip` from [GitHub Releases](https://github.com/faustozamparelli/gild/releases), unzip, and move `Gild.app` to `/Applications`.

### First launch (direct download)

Gild isn't notarized by Apple yet (that needs a paid developer account), so the first time you open a downloaded copy macOS says it *could not verify Gild is free of malware* and offers **Move to Trash** or **Done**:

1. Click **Done** — not Move to Trash.
2. Open **System Settings → Privacy & Security**, scroll to the bottom and click **Open Anyway** next to "Gild was blocked".
3. Confirm with **Open Anyway** and your password or Touch ID.

If macOS asks again after you download a new version, repeat the same steps. Prefer the terminal? `xattr -dr com.apple.quarantine /Applications/Gild.app` does the same.

## What's intentionally left out

Gild is opinionated so it stays fast, readable, and easy to use:

- **No full NLE timeline**: No multi-track B-roll stacking, keyframe curves, transitions pack, or color grading — reach for DaVinci Resolve or Final Cut Pro when a video needs that.
- **No Electron, accounts, cloud sync, or subscriptions**: Everything runs locally on your Mac using native Apple frameworks.
- **No heavy effects during capture**: Raw tracks write straight to disk while recording; backgrounds, shadows, layouts, auto-zoom, and captions run on the GPU during preview and export.
- **macOS only**: Built directly on `ScreenCaptureKit`, `AVFoundation`, `Core Image`, and `Metal` for macOS 15+.

## Keyboard shortcuts

Hover any button to see its shortcut; the keyboard icon in the top bar lists them all.

**Recording** (works from any app, Gild included)

| Key | Action |
| --- | --- |
| `⌃⌥⌘R` | Record / Stop (cancels the countdown while it runs) |
| `⌃⌥⌘A` | Drag out a screen area and record it |
| `⌃⌥⌘D` | Discard the take being recorded (with Gild in front, also the last take) |

**Playback**

| Key | Action |
| --- | --- |
| `Space` | Play / Pause |
| `←` / `→` | One frame back / forward |
| `⇧←` / `⇧→` | One second back / forward |
| `↑` / `↓` | Previous / next clip |

**Editing**

| Key | Action |
| --- | --- |
| `S` | Split clip at playhead |
| `[` / `]` | Trim start / end of the clip under the playhead |
| `⌥←` / `⌥→` | Move the selected clip left / right |
| `Delete` | Delete selected clip(s) |
| `⌘Z` / `⌘⇧Z` | Undo / Redo |

**Selection, view and project**

| Key | Action |
| --- | --- |
| `⇧ Click` / `⌘ Click` | Select a range of clips / add or remove a clip |
| `⌘A` / `Esc` | Select all clips / clear selection |
| `T` / `C` / `V` | Transcript panel / on-screen captions / edited video or live camera |
| `⌘N` / `⌘O` | New project / All projects |
| `⌘S` / `⌘E` | Save project (it also saves itself) / Export MP4 |
| `⌘T` | Add text at the playhead |

## Build and run

Requires **Apple Silicon**, **macOS 15+**, and Apple Command Line Tools (Swift 6) — no Xcode project or third-party GUI frameworks needed.

```sh
scripts/build.sh   # release build, strips symbols, assembles & signs build/Gild.app
scripts/run.sh     # builds, then opens the app
```

By default `scripts/build.sh` ad-hoc signs (`-`) with bundle id `com.faustozamparelli.gild` (set `GILD_SIGNING_IDENTITY="Your Signing Cert"` to keep TCC permissions across local rebuilds or notarize releases). Launch it through `open` so macOS grants screen, camera, and microphone permissions.

## Contributing

Pull requests, bug reports, and ideas are welcome — Gild is free to use and built in the open. If you want to propose a larger change or new capability, open an issue first so we can keep the app fast, native, and focused.

## Under the hood

### How recordings are stored

Each project lives in `~/Library/Application Support/Gild/Projects/<uuid>/` (or the folder you choose on the **Projects** screen) with `project.json`, `clips/clip-0001.mov`, `clips/clip-0002.mov`, ..., plus optional `transcripts/<clip>.json` and `cursor/<clip>.json` sidecars. Each **Stop** ends a clip. A clip is one QuickTime movie with one track per source in the order listed in `tracks` (screen, camera, system audio, microphone), all sharing the host clock so they start and end together.

Edits never touch the recorded movies. Each entry in `clips` plays `trimIn..trimOut` minus `cuts` at `speed`, with optional `layoutOverride` and `autoZoomOverride`; splitting creates two entries referencing the same file. Deleting an entry in the editor keeps its file for undo; exporting keeps the project, and **Delete Project** on the export bar or the Projects screen removes its whole folder and any background picture no other project uses. New fields decode with defaults, so older `project.json` files continue to open.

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

- `Sources/Gild/App` — app entry, recorder state, editor state (selection, edits, undo, shortcuts, export), self-tests
- `Sources/Gild/Model` — project, clip, video style, and persistence
- `Sources/Gild/Capture` — capture sources, screen visibility & menu-bar crop, recording engine, cursor tracker
- `Sources/Gild/Render` — edited composition, Core Image/Metal compositor (shared by preview and export), auto-zoom solver, captions, thumbnails, preview player, exporter
- `Sources/Gild/UI` — borderless theme/window chrome, top bar, preview, timeline, inspector
- `Sources/Gild/Transcript` — on-device transcription, silence/filler analysis, transcript panel

## License

Free to use under the Gild Source-Available Free Use License — see [LICENSE](LICENSE) and [THIRD_PARTY_LICENSES.txt](THIRD_PARTY_LICENSES.txt).
