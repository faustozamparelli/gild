# Ciak

A light native macOS recorder and editor for YouTube videos: it records the
screen (a display or one window), the camera, the microphone and system audio
into clips, which you then cut and arrange into one video.

Only Apple frameworks (ScreenCaptureKit, AVFoundation, SwiftUI/AppKit); no
image processing while recording. Requires macOS 15.

## Build and run

Needs only the Command Line Tools (Swift 6).

```sh
scripts/build.sh   # release build, assembles and signs build/Ciak.app
scripts/run.sh     # builds, then opens the app
```

The app is signed with the local identity "Ciak Local Signing" and has the
bundle id `dev.ciak.Ciak`; screen, camera and microphone permissions belong to
that pair, so keep both. Launch it through `open` (running the binary from a
shell fails with a screen capture permission error).

Headless engine check: `open -n build/Ciak.app --args --selftest 6` records a
short test project (add `--selftest-mode=face` or `=screen` for other modes)
and writes a report to `~/Library/Application Support/Ciak/selftest.log`.

## How recordings are stored

Each project is a folder `~/Library/Application Support/Ciak/Projects/<uuid>/`
with `project.json` and `clips/clip-0001.mov`, `clip-0002.mov`, ... Each pause
ends a clip. A clip is one QuickTime movie with one track per source, in the
order listed in the clip's `tracks` field (screen, camera, system audio,
microphone, skipping sources its mode does not record); each track also carries
its role as its track name. All tracks share the host clock, so they start and
end together.

## Transcripts

Each finished clip is transcribed in the background (Parakeet TDT 0.6B v3
through FluidAudio, on device, Italian and English) from its microphone track.
The result goes to `transcripts/<clip name>.json` in the project folder: words
with clip-time start/end and confidence, the full text, a guessed language and
a loudness envelope used to tell real silences from noisy gaps. The model is
read from `~/Library/Application Support/FluidAudio/Models/parakeet-tdt-0.6b-v3`
(shared with other FluidAudio apps); if it is missing, the transcript panel
offers to download it (~600 MB), never automatically.

Check: `open -n build/Ciak.app --args --selftest-transcript=<audio file>`
transcribes the audio as a test clip and writes
`~/Library/Application Support/Ciak/selftest-transcript.log`; add
`--transcript-debug` to see the panel instead of quitting.

## Layout

- `Sources/Ciak/App` app entry, recorder state, self-test
- `Sources/Ciak/Model` project and clip model, persistence
- `Sources/Ciak/Capture` capture sources and the recording engine
- `Sources/Ciak/UI` recorder window
- `Sources/Ciak/Transcript` transcription, silence/filler analysis, transcript panel
