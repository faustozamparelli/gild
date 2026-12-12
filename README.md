# Gild

Gild (working code name Ciak) is a light native macOS recorder and editor for YouTube videos: it records the
screen (a display or one window), the camera, the microphone and system audio
into clips, which you then cut and arrange into one video.

Only Apple frameworks (ScreenCaptureKit, AVFoundation, SwiftUI/AppKit); no
image processing while recording. Requires macOS 15.

## Build and run

Needs only the Command Line Tools (Swift 6).

```sh
scripts/build.sh   # release build, assembles and signs build/Gild.app
scripts/run.sh     # builds, then opens the app
```

The app is signed with the local identity "Ciak Local Signing" and has the
bundle id `dev.ciak.Ciak`; screen, camera and microphone permissions belong to
that pair, so keep both. Launch it through `open` (running the binary from a
shell fails with a screen capture permission error).

## Using it

One window records and edits. Pick Face, Face + Screen or Screen, the screen
or window and the camera, then Record. Pause ends a clip, which appears in the
timeline right away; Resume starts the next one; Discard last deletes the clip
being recorded or the last take. Stop ends the session.

While not recording, the preview plays the edited video exactly as it will be
exported (switch to Camera to frame yourself). Click a clip to select it and
move the playhead, drag to scrub. Space plays or pauses, S splits at the
playhead, Delete removes the selected clip, Command-Z undoes. The inspector
sets the selected clip's layout, speed (1x to 2x, pitch kept) and trim, and the
project's look: default layout, background, padding, corners, shadow, camera
bubble corner and size, microphone and Mac audio levels.

Export writes a 1920x1080 30 fps MP4 (H.264 High or HEVC, AAC 48 kHz stereo,
faststart) to the folder you choose; after a successful export the project's
clips are deleted, so only the video remains. A failed export keeps them.

## Checks

Headless engine check: `open -n build/Gild.app --args --selftest 6` records a
short test project (add `--selftest-mode=face` or `=screen` for other modes)
and writes a report to `~/Library/Application Support/Ciak/selftest.log`.
The self-tests never record your screen: they open a small green window with
a running counter and record that window (plus the camera and microphone).
While the Mac is locked the window gives no frames, so clips lack a screen
track.

Editor checks (add `--projects-root=<folder>` to keep test projects, and the
log, out of the real projects folder):

- `--selftest-export --selftest-out=<folder>` records two clips, checks undo
  and Discard last around takes still being finished and that trims never
  empty a clip, then splits, cuts,
  speeds up and re-lays them out, exports `export.mp4`, checks its duration
  against the edit, saves three frames as PNGs and deletes the project.
- `--selftest-ui --selftest-out=<folder>` records two 8 s clips, saves a
  picture of the window, measures CPU and memory (idle, recording, preview
  playback), times H.264 and HEVC exports and deletes the project.

## How recordings are stored

Each project is a folder `~/Library/Application Support/Ciak/Projects/<uuid>/`
with `project.json` and `clips/clip-0001.mov`, `clip-0002.mov`, ... Each pause
ends a clip. A clip is one QuickTime movie with one track per source, in the
order listed in the clip's `tracks` field (screen, camera, system audio,
microphone, skipping sources its mode does not record); each track also carries
its role as its track name. All tracks share the host clock, so they start and
end together.

Edits never touch the movies. Each entry of `clips` plays `trimIn..trimOut` of
its file minus the ranges in `cuts` (seconds of the file), at `speed`, with an
optional `layoutOverride`; a split makes two entries of the same file.
Deleting an entry in the editor keeps its file (so it can be undone); files go
with Discard last (the whole last take) or with the project after export. The project's
`style` holds the look. Fields added later decode with defaults, so older
`project.json` files still open.

## Transcripts

Each finished clip is transcribed in the background (waiting while a clip is recording, so recording stays light) (Parakeet TDT 0.6B v3
through FluidAudio, on device, Italian and English) from its microphone track.
The result goes to `transcripts/<clip name>.json` in the project folder: words
with clip-time start/end and confidence, the full text, a guessed language and
a loudness envelope used to tell real silences from noisy gaps. The model is
read from `~/Library/Application Support/FluidAudio/Models/parakeet-tdt-0.6b-v3`
(shared with other FluidAudio apps); if it is missing, the transcript panel
offers to download it (~600 MB), never automatically.

Check: `open -n build/Gild.app --args --selftest-transcript=<audio file>`
transcribes the audio as a test clip and writes
`~/Library/Application Support/Ciak/selftest-transcript.log`; add
`--transcript-debug` to see the panel instead of quitting.

## Layout

- `Sources/Ciak/App` app entry, recorder state, editor state (edits, undo,
  export), self-tests
- `Sources/Ciak/Model` project and clip model, persistence
- `Sources/Ciak/Capture` capture sources and the recording engine
- `Sources/Ciak/Render` the edited video: composition, Core Image compositor
  (shared by preview and export), export, thumbnails, preview player
- `Sources/Ciak/UI` the window: top bar, preview, timeline, inspector
- `Sources/Ciak/Transcript` transcription, silence/filler analysis, transcript panel
