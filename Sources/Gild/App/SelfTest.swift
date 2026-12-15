import AppKit
import AVFoundation
import ScreenCaptureKit

/// `--selftest <seconds> [--selftest-mode=face|faceAndScreen|screen]`:
/// records into a new project (Face + Screen unless a mode is given) two clips of `seconds / 2` with a pause/resume
/// between them, then a third clip discarded while recording and a fourth
/// discarded right after pausing (while its file is still being finished),
/// stops, writes a report to `~/Library/Application Support/Gild/selftest.log`
/// and quits. Clips 1 and 2 should remain.
@MainActor
struct SelfTest {
    let state: AppState
    let seconds: Double
    let mode: RecordingMode

    /// Runs the self-test named in the launch arguments, if any. Options are
    /// single tokens on purpose: a bare extra word in the launch arguments
    /// keeps SwiftUI from opening the window.
    static func runFromArguments(editor: Editor) async {
        let arguments = CommandLine.arguments
        func option(_ name: String) -> String? {
            arguments.first { $0.hasPrefix("--\(name)=") }.map { String($0.dropFirst(name.count + 3)) }
        }
        let output = URL(fileURLWithPath: option("selftest-out") ?? NSTemporaryDirectory(), isDirectory: true)
        if let index = arguments.firstIndex(of: "--selftest") {
            let seconds = arguments.dropFirst(index + 1).first.flatMap(Double.init) ?? 6
            let mode = option("selftest-mode").flatMap(RecordingMode.init(rawValue:)) ?? .faceAndScreen
            await SelfTest(state: editor.state, seconds: seconds, mode: mode).run()
        } else if arguments.contains("--selftest-export") {
            await EditorSelfTest(editor: editor, output: output).runExport()
        } else if arguments.contains("--selftest-ui") {
            await EditorSelfTest(editor: editor, output: output).runUI()
        } else if arguments.contains("--selftest-visual") {
            await EditorSelfTest(editor: editor, output: output).runVisual()
        }
    }

    func run() async {
        var log: [String] = []
        func note(_ line: String) { log.append(line) }

        state.newProject()
        state.mode = mode
        guard let window = await TestWindow.select(in: state) else {
            note("FAIL: cannot capture the test window; not recording")
            let url = ProjectStore.defaultRoot.deletingLastPathComponent().appendingPathComponent("selftest.log")
            try? (log.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
            NSApp.terminate(nil)
            return
        }
        note("test window: \(window)")
        await state.applySources()
        note("message before start: \(state.message ?? "none")")
        // Let the sources warm up as they would with the window open.
        try? await Task.sleep(for: .seconds(1))

        let half = Duration.milliseconds(Int(seconds * 500))
        note("record: \(time { state.record() }) ms")
        try? await Task.sleep(for: half)
        note("pause: \(time { state.pause() }) ms")
        try? await Task.sleep(for: .seconds(1))
        note("resume: \(time { state.resume() }) ms")
        try? await Task.sleep(for: half)
        note("pause: \(time { state.pause() }) ms")
        try? await Task.sleep(for: .milliseconds(300))
        note("resume: \(time { state.resume() }) ms")
        try? await Task.sleep(for: .milliseconds(1500))
        note("discard (while recording): \(time { state.discardLast() }) ms")
        note("resume: \(time { state.resume() }) ms")
        try? await Task.sleep(for: .seconds(1))
        note("pause: \(time { state.pause() }) ms")
        note("discard (just paused): \(time { state.discardLast() }) ms")
        note("stop: \(time { state.stop() }) ms")
        while state.finishingCount > 0 { try? await Task.sleep(for: .milliseconds(50)) }

        if let project = state.project {
            note("project: \(state.store.folder(for: project.id).path)")
            for clip in project.clips {
                note("clip \(clip.fileName) \(clip.mode.rawValue) \(clip.status.rawValue) \(String(format: "%.3f", clip.duration)) s tracks \(clip.tracks.map(\.rawValue))")
            }
            let files = (try? FileManager.default.contentsOfDirectory(atPath: state.store.clipsFolder(for: project.id).path)) ?? []
            note("files: \(files.sorted())")
        }
        note("message: \(state.message ?? "none")")

        let url = ProjectStore.defaultRoot.deletingLastPathComponent().appendingPathComponent("selftest.log")
        try? (log.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        NSApp.terminate(nil)
    }

    private func time(_ action: () -> Void) -> Int {
        let start = Date()
        action()
        return Int(Date().timeIntervalSince(start) * 1000)
    }
}

/// Editor checks; each writes `selftest.log` next to the projects and quits.
///
/// `--selftest-export --selftest-out=<dir>`: from a fixed style (captions on,
/// 1.2x default speed; the user's saved style is put back on exit), records two
/// Face + Screen clips (3 s each, with a pause), splits clip 1 in the middle (first half Face
/// layout), cuts 0.5 s from its second half, plays clip 2 at 1.5x, uses
/// Screen + face as the project layout, exports `<dir>/export.mp4`, checks
/// its duration, size and audio, saves three frames as PNGs, and deletes
/// the project.
///
/// `--selftest-ui --selftest-out=<dir>`: records two 8 s clips, measures CPU
/// and memory while recording, idle and playing the preview, saves a
/// picture of the window as `<dir>/editor.png`, and deletes the project.
@MainActor
struct EditorSelfTest {
    let editor: Editor
    let output: URL
    private var state: AppState { editor.state }

    private final class Log {
        var lines: [String] = []
        func note(_ line: String) { lines.append(line) }
        func write() {
            let url = ProjectStore.defaultRoot.deletingLastPathComponent().appendingPathComponent("selftest.log")
            try? (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        }
    }

    /// Returns false (recording nothing) if the test window cannot be captured.
    private func recordTwoClips(seconds: Double, log: Log) async -> Bool {
        state.newProject()
        state.mode = .faceAndScreen
        guard let window = await TestWindow.select(in: state) else {
            log.note("FAIL: cannot capture the test window; not recording")
            return false
        }
        log.note("test window: \(window)")
        await state.applySources()
        try? await Task.sleep(for: .seconds(1))
        state.record()
        log.note("recording clip 1: " + (await Usage.measure(seconds: seconds)))
        state.pause()
        try? await Task.sleep(for: .seconds(1))
        state.resume()
        log.note("recording clip 2: " + (await Usage.measure(seconds: seconds)))
        state.stop()
        while state.finishingCount > 0 { try? await Task.sleep(for: .milliseconds(50)) }
        log.note("message: \(state.message ?? "none")")
        return true
    }

    private func waitForFinishing() async {
        while state.finishingCount > 0 { try? await Task.sleep(for: .milliseconds(50)) }
    }

    /// Edits around takes that are still being finished, after recording two
    /// clips: undo must bring back finished clips as finished, "Discard last"
    /// must delete only its own take's file, and trims must never empty a clip.
    /// Leaves the two clips as they were.
    private func checkUndoAndDiscard(log: Log) async {
        guard let project = state.project, project.editedClips.count == 2 else { return }
        let first = project.editedClips[0], second = project.editedClips[1]
        let folder = state.store.clipsFolder(for: project.id)
        func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path) }
        func check(_ ok: Bool, _ what: String) { log.note("\(ok ? "OK" : "FAIL"): \(what)") }

        // Delete clip 1 in the editor (its file stays for undo).
        editor.selectedClipID = first.id
        editor.deleteSelected()
        // Record a take and edit while it is still being finished.
        state.record()
        try? await Task.sleep(for: .seconds(1))
        state.pause()
        editor.setSpeed(1.25, for: second.id)
        state.stop()
        await waitForFinishing()
        editor.undo()
        let take = state.project?.clips.last
        check(take?.status == .complete && (take?.duration ?? 0) > 0.5 && take?.fileName != second.fileName,
              "undo keeps the finished take finished (\(take?.status.rawValue ?? "none"), \(String(format: "%.2f", take?.duration ?? 0)) s)")
        state.discardLast()
        // Discard a take right after pausing, while its file is being finished.
        state.record()
        let discarded = state.project?.clips.last?.fileName ?? "?"
        try? await Task.sleep(for: .seconds(1))
        state.pause()
        state.discardLast()
        state.stop()
        await waitForFinishing()
        check(exists(first.fileName) && !exists(discarded) && take.map { !exists($0.fileName) } == true,
              "discard deletes only its take (\(first.fileName) kept, \(discarded) and \(take?.fileName ?? "?") gone)")
        editor.undo()
        let restored = state.project?.editedClips ?? []
        check(restored.map(\.id) == [first.id, second.id] && restored == [first, second], "undo brings clip 1 back unchanged")

        // Trims at a clip's edges change nothing; trimming with no clip selected trims the clip under the playhead.
        await waitForPreview()
        try? await Task.sleep(for: .milliseconds(500))
        let before = state.project?.clips
        editor.clearSelection()
        editor.player.seek(to: 0)
        editor.trimAtPlayhead(keepAfter: true)
        editor.trimAtPlayhead(keepAfter: false)
        editor.player.seek(to: editor.player.duration)
        editor.trimAtPlayhead(keepAfter: false)
        check(state.project?.clips == before && !(state.project?.editedClips.contains { $0.editedDuration <= 0 } ?? true),
              "trims at the edges keep every clip")
        // Trim start of clip 1 with NO clip selected, then undo back to original.
        editor.clearSelection()
        editor.player.seek(to: first.editedDuration / 2)
        editor.trimAtPlayhead(keepAfter: true)
        let afterTrim = state.project?.editedClips.first?.editedDuration ?? 0
        check(afterTrim > 0.1 && afterTrim < first.editedDuration - 0.1,
              "unselected trim trims clip under playhead (\(String(format: "%.2f", afterTrim)) s < \(String(format: "%.2f", first.editedDuration)) s)")
        editor.undo()
        check(state.project?.clips == before, "undo restores unselected trim")
        editor.clearSelection()
    }

    /// Makes new projects start from `style` instead of the user's saved one, so
    /// the results don't depend on it. Call the returned closure on exit: it puts
    /// the user's saved style back byte for byte.
    private func useStyle(_ style: VideoStyle) -> () -> Void {
        let saved = UserDefaults.standard.data(forKey: VideoStyle.lastUsedKey)
        VideoStyle.lastUsed = style
        return { [editor] in
            // A pending debounced style save would otherwise land after the restore.
            editor.flushPendingSave()
            if let saved {
                UserDefaults.standard.set(saved, forKey: VideoStyle.lastUsedKey)
            } else {
                UserDefaults.standard.removeObject(forKey: VideoStyle.lastUsedKey)
            }
        }
    }

    private func waitForPreview() async {
        for _ in 0..<100 where editor.player.duration == 0 { try? await Task.sleep(for: .milliseconds(50)) }
    }

    func runExport() async {
        let log = Log()
        // A fixed style: captions burned in, and every clip sped up (retimed audio is
        // where composition rounding bugs show up).
        var testStyle = VideoStyle()
        testStyle.captionsEnabled = true
        testStyle.defaultSpeed = 1.2
        let restoreStyle = useStyle(testStyle)
        // 4K regardless of the user's export setting (put back on exit).
        let saved4K = UserDefaults.standard.object(forKey: "gild.exports4K")
        editor.exports4K = true
        defer {
            if let saved4K { UserDefaults.standard.set(saved4K, forKey: "gild.exports4K") } else { UserDefaults.standard.removeObject(forKey: "gild.exports4K") }
            restoreStyle(); log.write(); NSApp.terminate(nil)
        }
        try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        guard await recordTwoClips(seconds: 3, log: log) else { return }
        await checkUndoAndDiscard(log: log)
        guard let project = state.project, project.editedClips.count == 2 else {
            log.note("FAIL: expected 2 clips, got \(state.project?.editedClips.count ?? 0)")
            return
        }
        let first = project.editedClips[0], second = project.editedClips[1]
        log.note("recorded: \(String(format: "%.3f", first.duration)) s + \(String(format: "%.3f", second.duration)) s")
        await waitForPreview()
        log.note("preview: \(String(format: "%.3f", editor.player.duration)) s, error: \(editor.player.error ?? "none")")

        editor.editStyle { $0.layout = .screenWithFace }
        editor.player.seek(to: first.editedDuration / 2)
        editor.splitAtPlayhead()
        guard let clips = state.project?.editedClips, clips.count == 3 else {
            log.note("FAIL: split did not make 3 clips")
            return
        }
        editor.setLayout(.face, for: clips[0].id)
        editor.applyCuts(clipID: clips[1].id, ranges: [(clips[1].trimIn + 0.3)...(clips[1].trimIn + 0.8)])
        editor.setSpeed(1.5, for: clips[2].id)
        // Clip 3 is muted on its own: its stretch of the export must be silent.
        editor.setMuted(microphone: true, systemAudio: true, for: [clips[2].id])
        // A text over all of clip 3 (shows in frame-3.png), and one in the
        // part of clip 2 that was cut (must not show anywhere).
        editor.edit { all in
            if let i = all.firstIndex(where: { $0.id == clips[2].id }) {
                var text = ClipText(text: "Text test", start: all[i].trimIn, end: all[i].playEnd)
                text.look = .box
                text.y = 0.3
                all[i].texts.append(text)
            }
            if let i = all.firstIndex(where: { $0.id == clips[1].id }) {
                all[i].texts.append(ClipText(text: "Cut away", start: all[i].trimIn + 0.35, end: all[i].trimIn + 0.75))
            }
        }
        let shownTexts = editor.placedTexts.map(\.text.text)
        log.note("\(shownTexts == ["Text test"] ? "OK" : "FAIL"): texts shown \(shownTexts) (a text inside a cut is hidden)")
        let edited = state.project!.editedClips
        for (i, clip) in edited.enumerated() {
            log.note("edited clip \(i + 1): \(clip.fileName) kept \(clip.keptRanges.map { String(format: "%.3f-%.3f", $0.start, $0.end) }) speed \(clip.speed) layout \(clip.layoutOverride?.rawValue ?? "default") -> \(String(format: "%.3f", clip.editedDuration)) s")
        }
        let expected = state.project!.editedDuration
        // Middle of each edited clip, in edited time.
        var starts: [Double] = []
        var t = 0.0
        for clip in edited { starts.append(t + clip.editedDuration / 2); t += clip.editedDuration }
        log.note("expected duration: \(String(format: "%.3f", expected)) s")
        // Instructions ending even a nanosecond early fail the export ("The video could not be composed").
        if let current = state.project,
           let video = try? await EditedVideo.build(clips: current.editedClips, folder: state.store.clipsFolder(for: current.id)) {
            let end = video.videoComposition(style: current.style).instructions.last?.timeRange.end ?? .zero
            let covered = CMTimeCompare(end, video.composition.duration) >= 0
            log.note("\(covered ? "OK" : "FAIL"): drawing instructions reach the end (\(end.value)/\(end.timescale) vs composition \(video.composition.duration.value)/\(video.composition.duration.timescale))")
        }

        let url = output.appendingPathComponent("export.mp4")
        let folder = state.store.folder(for: project.id)
        guard let seconds = await editor.export(to: url) else {
            log.note("FAIL: export: \(state.message ?? "?")")
            return
        }
        log.note("export: \(String(format: "%.2f", seconds)) s for \(String(format: "%.2f", expected)) s of video = \(String(format: "%.1f", expected / seconds))x real time")
        log.note("project folder deleted: \(!FileManager.default.fileExists(atPath: folder.path)), project now: \(state.project == nil ? "none" : "still open")")

        let asset = AVURLAsset(url: url)
        let duration = (try? await asset.load(.duration).seconds) ?? 0
        let tracks = (try? await asset.load(.tracks)) ?? []
        for track in tracks {
            let size = (try? await track.load(.naturalSize)) ?? .zero
            let rate = (try? await track.load(.nominalFrameRate)) ?? 0
            let formats = (try? await track.load(.formatDescriptions)) ?? []
            let codec = formats.first.map { FourCharCode.string($0.mediaSubType.rawValue) } ?? "?"
            let audio = formats.first?.audioStreamBasicDescription
            log.note("track \(track.mediaType.rawValue) \(codec) \(track.mediaType == .video ? "\(Int(size.width))x\(Int(size.height)) \(rate) fps" : "\(audio.map { "\(Int($0.mSampleRate)) Hz \($0.mChannelsPerFrame) ch" } ?? "")")")
        }
        // Peak level in the middle half of clip 2 (sound on) and clip 3 (muted).
        if edited.count == 3 {
            let clip2Start = edited[0].editedDuration, clip3Start = clip2Start + edited[1].editedDuration
            let on = await Self.peakDB(asset: asset, from: clip2Start + edited[1].editedDuration * 0.25, length: edited[1].editedDuration * 0.5)
            let muted = await Self.peakDB(asset: asset, from: clip3Start + edited[2].editedDuration * 0.25, length: edited[2].editedDuration * 0.5)
            log.note("\(muted < -80 && muted < on ? "OK" : "FAIL"): muted clip is silent (peak \(String(format: "%.1f", muted)) dB vs \(String(format: "%.1f", on)) dB in an unmuted clip)")
        }
        let ok = abs(duration - expected) <= 0.05
        log.note("duration \(String(format: "%.3f", duration)) s (expected \(String(format: "%.3f", expected))): \(ok ? "OK" : "FAIL")")

        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        for (i, time) in starts.enumerated() {
            if let image = try? await generator.image(at: CMTime(seconds: time, preferredTimescale: 600)).image {
                let png = output.appendingPathComponent("frame-\(i + 1).png")
                Usage.writePNG(image, to: png)
                log.note("frame \(i + 1) at \(String(format: "%.2f", time)) s -> \(png.path)")
            }
        }
    }

    /// Loudest sample (dBFS) of the first audio track between `from` and `from + length` seconds.
    private static func peakDB(asset: AVURLAsset, from: Double, length: Double) async -> Double {
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
              let reader = try? AVAssetReader(asset: asset) else { return 0 }
        reader.timeRange = CMTimeRange(start: CMTime(seconds: from, preferredTimescale: 48_000),
                                       duration: CMTime(seconds: length, preferredTimescale: 48_000))
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false,
        ])
        reader.add(output)
        guard reader.startReading() else { return 0 }
        var peak: Float = 0
        while let buffer = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            var length = 0
            var pointer: UnsafeMutablePointer<CChar>?
            guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length,
                                              dataPointerOut: &pointer) == noErr, let pointer else { continue }
            pointer.withMemoryRebound(to: Float.self, capacity: length / 4) { samples in
                for i in 0..<(length / 4) { peak = max(peak, abs(samples[i])) }
            }
        }
        return peak > 0 ? 20 * log10(Double(peak)) : -120
    }

    func runUI() async {
        let log = Log()
        defer { log.write(); NSApp.terminate(nil) }
        try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        log.note("idle before recording: " + (await Usage.measure(seconds: 5)))
        guard await recordTwoClips(seconds: 8, log: log) else { return }
        await waitForPreview()
        editor.selectedClipID = state.project?.editedClips.last?.id
        editor.player.seek(to: (state.project?.editedClips.first?.editedDuration ?? 0) * 0.6)
        try? await Task.sleep(for: .seconds(2))
        await screenshot(log: log)
        log.note("idle with editor: " + (await Usage.measure(seconds: 5)))
        for size in [CGSize(width: 1280, height: 720), EditedVideo.canvas, CGSize(width: 1280, height: 720)] {
            PreviewPlayer.renderSize = size
            editor.player.clear()
            editor.refreshPreview()
            await waitForPreview()
            editor.player.togglePlay()
            try? await Task.sleep(for: .seconds(3))  // decoder and GPU warm-up
            // Lets an outside profiler know playback is being measured.
            FileManager.default.createFile(atPath: output.appendingPathComponent("playing-\(Int(size.width))").path, contents: nil)
            log.note("playing preview at \(Int(size.width))x\(Int(size.height)): " + (await Usage.measure(seconds: 8)) + ", dropped frames \(editor.player.droppedFrames)")
            editor.player.pause()
        }
        PreviewPlayer.renderSize = CGSize(width: 1280, height: 720)
        let length = state.project?.editedDuration ?? 0
        for hevc in [false, true] {
            editor.exportsHEVC = hevc
            let url = output.appendingPathComponent(hevc ? "export-hevc.mp4" : "export.mp4")
            if let seconds = await editor.export(to: url, deleteProject: hevc) {
                let size = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int ?? 0) / 1_000_000
                log.note("export \(hevc ? "HEVC" : "H.264"): \(String(format: "%.2f", seconds)) s for \(String(format: "%.2f", length)) s = \(String(format: "%.1f", length / seconds))x real time, \(size) MB")
            } else {
                log.note("FAIL: export \(state.message ?? "")")
            }
        }
        editor.exportsHEVC = false
        log.note("project after export: \(state.project == nil ? "deleted" : "kept"), thumbnails cached: \(editor.thumbnails.frames.count)")
    }

    func runVisual() async {
        let log = Log()
        // Start from the default style, not the user's saved one (restored on exit):
        // e.g. a saved default speed of 1.2x would retime the clips and shift every timed check.
        let restoreStyle = useStyle(VideoStyle())
        let savedShowsTranscript = editor.showsTranscript
        defer {
            restoreStyle()
            if editor.showsTranscript != savedShowsTranscript { editor.toggleTranscript() }
            log.write()
            NSApp.terminate(nil)
        }
        try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        func check(_ ok: Bool, _ what: String) { log.note("\(ok ? "OK" : "FAIL"): \(what)") }

        guard await recordTwoClips(seconds: 3, log: log) else { return }
        await waitForPreview()
        guard let project = state.project, project.editedClips.count == 2 else {
            log.note("FAIL: expected 2 clips")
            return
        }

        // Write synthetic transcripts so we can visually inspect both transcript follow-playback and burned-in captions.
        let projectFolder = state.store.folder(for: project.id)
        let c1 = project.editedClips[0]
        let c2 = project.editedClips[1]
        let words1: [TranscriptWord] = [
            .init(text: "Welcome", start: 0.1, end: 0.55, confidence: 0.98),
            .init(text: "to", start: 0.56, end: 0.72, confidence: 0.99),
            .init(text: "Gild,", start: 0.75, end: 1.15, confidence: 0.97),
            .init(text: "a", start: 1.20, end: 1.32, confidence: 0.99),
            .init(text: "clean", start: 1.35, end: 1.75, confidence: 0.96),
            .init(text: "studio", start: 1.80, end: 2.25, confidence: 0.98),
            .init(text: "recorder.", start: 2.30, end: 2.85, confidence: 0.97),
        ]
        let words2: [TranscriptWord] = [
            .init(text: "Now", start: 0.1, end: 0.45, confidence: 0.98),
            .init(text: "with", start: 0.48, end: 0.80, confidence: 0.99),
            .init(text: "sharp", start: 0.85, end: 1.30, confidence: 0.97),
            .init(text: "layouts", start: 1.35, end: 1.90, confidence: 0.98),
            .init(text: "and", start: 1.95, end: 2.20, confidence: 0.99),
            .init(text: "captions.", start: 2.25, end: 2.85, confidence: 0.97),
        ]
        let t1 = ClipTranscript(
            clipFileName: c1.fileName,
            sourceTrack: .microphone,
            language: "en",
            text: words1.map(\.text).joined(separator: " "),
            duration: c1.duration,
            words: words1,
            energyStep: 0.05,
            energy: [],
            model: "selftest"
        )
        let t2 = ClipTranscript(
            clipFileName: c2.fileName,
            sourceTrack: .microphone,
            language: "en",
            text: words2.map(\.text).joined(separator: " "),
            duration: c2.duration,
            words: words2,
            energyStep: 0.05,
            energy: [],
            model: "selftest"
        )
        try? TranscriptFiles.write(t1, to: TranscriptFiles.url(clipFileName: c1.fileName, projectFolder: projectFolder))
        try? TranscriptFiles.write(t2, to: TranscriptFiles.url(clipFileName: c2.fileName, projectFolder: projectFolder))
        TranscriptionService.shared.setTranscript(t1, projectID: project.id)
        TranscriptionService.shared.setTranscript(t2, projectID: project.id)

        // Write synthetic CursorTracks: Clip 1 has a calm click on the counter at t=1.0s followed by
        // frantic rapid mouse waving from t=2.0..2.7s; Clip 2 has a click at t=1.0s.
        var cursorSamples1: [CursorSample] = [
            .init(t: 0.2, x: 0.50, y: 0.50, clicked: false),
            .init(t: 1.0, x: 0.32, y: 0.48, clicked: true),
            .init(t: 1.5, x: 0.34, y: 0.49, clicked: false),
            .init(t: 1.9, x: 0.35, y: 0.48, clicked: false),
        ]
        // Rapid frantic waving back and forth across screen to test anti-motion-sickness behavior.
        for step in 0..<18 {
            let t = 2.0 + Double(step) * 0.04
            let x: Float = (step % 2 == 0) ? 0.10 : 0.90
            cursorSamples1.append(.init(t: t, x: x, y: 0.50, clicked: false))
        }
        let cursorTrack1 = CursorTrack(clipFileName: c1.fileName, samples: cursorSamples1)
        let cursorTrack2 = CursorTrack(clipFileName: c2.fileName, samples: [
            .init(t: 0.3, x: 0.50, y: 0.50, clicked: false),
            .init(t: 1.0, x: 0.72, y: 0.35, clicked: true),
            .init(t: 2.0, x: 0.72, y: 0.35, clicked: false),
        ])
        try? CursorFiles.write(cursorTrack1, to: CursorFiles.url(clipFileName: c1.fileName, projectFolder: projectFolder))
        try? CursorFiles.write(cursorTrack2, to: CursorFiles.url(clipFileName: c2.fileName, projectFolder: projectFolder))

        // Verify AutoZoom solver: Steady stays locked during frantic waving, Follow pulls back on waving,
        // per-clip override disables zoom on Clip 2, and Face-only clips never zoom.
        var steadyStyle = VideoStyle()
        steadyStyle.autoZoomEnabled = true
        steadyStyle.autoZoomStrength = .medium
        steadyStyle.autoZoomBehavior = .steady
        if let steadyTrack = AutoZoomBuilder.buildPartTrack(clip: c1, partStart: 0, partDuration: c1.editedDuration, style: steadyStyle, cursorTrack: cursorTrack1) {
            let atClick = steadyTrack.state(at: 1.45)
            let duringWave = steadyTrack.state(at: 2.35)
            check(atClick.scale > 1.5 && abs(atClick.focusX - 0.32) < 0.08,
                  "AutoZoom Steady zooms cleanly onto click (scale \(String(format: "%.2f", atClick.scale))x, focusX \(String(format: "%.2f", atClick.focusX)))")
            check(abs(duringWave.focusX - atClick.focusX) < 0.05,
                  "AutoZoom Steady stays calm during frantic mouse waving (dx \(String(format: "%.3f", abs(duringWave.focusX - atClick.focusX))))")
        } else {
            check(false, "AutoZoom Steady track was nil")
        }
        var followStyle = steadyStyle
        followStyle.autoZoomBehavior = .follow
        if let followTrack = AutoZoomBuilder.buildPartTrack(clip: c1, partStart: 0, partDuration: c1.editedDuration, style: followStyle, cursorTrack: cursorTrack1) {
            let calmScale = followTrack.state(at: 1.45).scale
            let waveScale = followTrack.state(at: 2.40).scale
            check(waveScale < calmScale - 0.1,
                  "AutoZoom Follow pulls back zoom during rapid waving (\(String(format: "%.2f", waveScale))x < \(String(format: "%.2f", calmScale))x)")
        } else {
            check(false, "AutoZoom Follow track was nil")
        }
        var disabledClip = c2
        disabledClip.autoZoomOverride = false
        check(AutoZoomBuilder.buildPartTrack(clip: disabledClip, partStart: 0, partDuration: c2.editedDuration, style: steadyStyle, cursorTrack: cursorTrack2) == nil,
              "per-clip autoZoomOverride = false disables zoom")
        var faceOnlyClip = c1
        faceOnlyClip.tracks = [.camera, .microphone]
        check(AutoZoomBuilder.buildPartTrack(clip: faceOnlyClip, partStart: 0, partDuration: c1.editedDuration, style: steadyStyle, cursorTrack: cursorTrack1) == nil,
              "face-only clip never auto-zooms")

        // 1. Test multi-select + batch edits + single-step undo + single-key shortcuts.
        editor.player.seek(to: c1.editedDuration / 2)
        check(editor.handleKey(code: 1, key: "s", modifiers: []), "shortcut S splits")
        let three = state.project?.editedClips ?? []
        check(three.count == 3, "split produced 3 clips (\(three.count))")
        if three.count == 3 {
            editor.selectClip(three[0].id)
            editor.selectClip(three[2].id, shift: true)
            check(editor.selectedClipIDs.count == 3, "Shift+click range selects all 3 clips")
            editor.setSpeed(1.5, for: editor.selectedClipIDs)
            check(state.project?.editedClips.allSatisfy { $0.speed == 1.5 } == true, "batch speed applies to all selected clips")
            editor.undo()
            check(state.project?.editedClips.allSatisfy { $0.speed == 1.0 } == true, "single undo reverts batch speed")
            check(editor.handleKey(code: 6, key: "z", modifiers: [.command, .shift]), "shortcut Cmd+Shift+Z triggers redo")
            check(state.project?.editedClips.allSatisfy { $0.speed == 1.5 } == true, "redo restores batch speed")
            editor.undo()

            // Test clip reordering + single-step undo
            let firstID = state.project!.editedClips[0].id
            editor.moveClip(id: firstID, toEditedIndex: 2)
            check(state.project?.editedClips.last?.id == firstID, "moveClip reorders clip 1 to end")
            editor.undo()
            check(state.project?.editedClips.first?.id == firstID, "undo restores clip order")

            // Test unselected playhead trim via single-key shortcut Q
            editor.clearSelection()
            let preLen = state.project!.editedClips[0].editedDuration
            editor.player.seek(to: preLen * 0.4)
            check(editor.handleKey(code: 33, key: "[", modifiers: []), "shortcut [ trims start without selection")
            check(state.project!.editedClips[0].editedDuration < preLen - 0.1, "clip 1 shortened by [ trim")
            editor.undo()

            // Test single-key toggles T (transcript) and C (captions)
            let origT = editor.showsTranscript
            _ = editor.handleKey(code: 17, key: "t", modifiers: [])
            check(editor.showsTranscript == !origT, "shortcut T toggles transcript")
            _ = editor.handleKey(code: 17, key: "t", modifiers: [])
            let origC = editor.style.captionsEnabled
            _ = editor.handleKey(code: 8, key: "c", modifiers: [])
            check(editor.style.captionsEnabled == !origC, "shortcut C toggles captions")
            _ = editor.handleKey(code: 8, key: "c", modifiers: [])

            // Test CaptureOptions filter creation & menu bar crop
            var opts = ScreenCaptureOptions()
            opts.showMenuBar = false
            opts.showDockAndSwitcher = false
            opts.showNotifications = false
            check(opts.excludedBundleIdentifiers.contains("com.apple.dock") && opts.excludedBundleIdentifiers.contains("com.apple.notificationcenterui"),
                  "ScreenCaptureOptions excludes Dock/Cmd+Tab and Notifications when toggled off")
            if let shareable = try? await CaptureSources.shareableContent(), let firstDisplay = shareable.displays.first {
                let displayID = "display-\(firstDisplay.displayID)"
                let cropOff = CaptureSources.menuBarCrop(for: displayID, in: shareable, options: opts)
                let cropOn = CaptureSources.menuBarCrop(for: displayID, in: shareable, options: ScreenCaptureOptions())
                check(cropOff >= 20 && cropOn == 0, "menu bar crop active when off (\(Int(cropOff)) pt) and 0 when on")
                let appIDs = Set(shareable.applications.map(\.bundleIdentifier))
                // Control Center is only listed on some macOS setups; the Dock always is.
                check(appIDs.contains("com.apple.dock"),
                      "shareableContent includes the Dock for exclusion (\(appIDs.filter { $0.contains("dock") || $0.contains("controlcenter") || $0.contains("notification") }.sorted()))")
            }
            check(VideoStyle().mirrorCamera == true, "mirrorCamera defaults to true for new users")
            check(VideoStyle().watermarkCorner == .bottomLeft, "watermarkCorner defaults to bottomLeft")
            let legacy = try? JSONDecoder().decode(VideoStyle.self, from: Data(#"{"layout":"sideBySideReversed"}"#.utf8))
            let legacyGeometry = legacy.map { FrameGeometry(layout: $0.layout, canvas: EditedVideo.canvas, style: $0, screenSize: nil) }
            check(legacy?.layout == .sideBySide && legacy?.swapSides == true
                  && (legacyGeometry?.cameraRect?.minX ?? 1) < (legacyGeometry?.screenRect?.minX ?? 0),
                  "old Face + screen layout opens as Side by side, camera on the left")
            editor.editStyle { $0.mirrorCamera = false }
            editor.flushPendingSave()
            check(VideoStyle.lastUsed.mirrorCamera == false, "mirrorCamera change persists in VideoStyle.lastUsed")
            editor.editStyle { $0.mirrorCamera = true }
            editor.flushPendingSave()

            // Test inline word edit, revision increment, SRT formatting, and project listing
            let revBefore = TranscriptionService.shared.revision
            TranscriptionService.shared.updateWord(at: 2, to: "Gild!", clipFileName: c1.fileName, projectID: project.id, projectFolder: projectFolder)
            let updatedText = TranscriptionService.shared.transcript(of: c1, in: project.id)?.text ?? ""
            check(TranscriptionService.shared.revision > revBefore && updatedText.contains("Gild!"),
                  "inline word edit updates transcript and bumps revision")
            let testCues = CaptionBuilder.build(project: state.project!, transcripts: [c1.fileName: TranscriptionService.shared.transcript(of: c1, in: project.id)!])
            let srt = CaptionBuilder.formatSRT(testCues)
            check(srt.contains("1\n") && srt.contains(" --> ") && srt.contains("Gild!"),
                  "CaptionBuilder.formatSRT outputs valid SRT")
            check(!state.availableProjects().isEmpty, "availableProjects lists active project")
        }

        // Undo back to clean 2 clips, turn captions ON, set crisp light backdrop so shadow & captions pop.
        editor.undo()
        editor.editStyle {
            $0.layout = .screenWithFace
            $0.background = "sand"
            $0.shadow = true
            $0.captionsEnabled = true
        }
        editor.refreshPreview()
        await waitForPreview()
        try? await Task.sleep(for: .milliseconds(800))

        // Ensure window titlebar buttons are hidden.
        if let win = NSApp.windows.first(where: { $0.isVisible && $0.title == "Gild" }) {
            let hidden = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].allSatisfy {
                win.standardWindowButton($0)?.isHidden == true
            }
            check(hidden, "traffic light buttons are hidden")
        }

        // Screenshot 1: Dark Mode (pure black), Captions ON, Transcript visible & following Clip 1 (while Clip 2 selected!).
        NSApp.appearance = NSAppearance(named: .darkAqua)
        if !editor.showsTranscript { editor.toggleTranscript() }
        editor.selectedClipID = state.project?.editedClips.last?.id
        editor.player.seek(to: 1.55)
        try? await Task.sleep(for: .milliseconds(900))
        await screenshot(named: "01-dark-editor-captions.png", log: log)

        // Screenshot 2: Dark Mode, Multi-select (both clips selected via Shift), Transcript HIDDEN!
        if let clips = state.project?.editedClips, clips.count >= 2 {
            editor.selectClip(clips[0].id)
            editor.selectClip(clips[1].id, shift: true)
        }
        if editor.showsTranscript { editor.toggleTranscript() }
        editor.editStyle { $0.layout = .screenWithCard }
        editor.player.seek(to: 1.55)
        try? await Task.sleep(for: .milliseconds(900))
        await screenshot(named: "02-dark-multiselect-notranscript.png", log: log)

        // Screenshot 3: Light Mode (pure white), Transcript OPEN & following Clip 2!
        NSApp.appearance = NSAppearance(named: .aqua)
        if !editor.showsTranscript { editor.toggleTranscript() }
        editor.clearSelection()
        editor.editStyle {
            $0.layout = .sideBySide
            $0.swapSides = true
            $0.background = "emerald"
        }
        let clip2Mid = (state.project?.editedClips.first?.editedDuration ?? 3.0) + 1.1
        editor.player.seek(to: clip2Mid)
        try? await Task.sleep(for: .milliseconds(900))
        await screenshot(named: "03-light-editor.png", log: log)
        NSApp.appearance = nil

        // Render full-HD 1920x1080 sample frames for all new layouts + directional shadow + captions!
        if let proj = state.project {
            let folder = state.store.clipsFolder(for: proj.id)
            if let video = try? await EditedVideo.build(clips: proj.editedClips, folder: folder) {
                let cues = CaptionBuilder.build(project: proj, transcripts: [c1.fileName: t1, c2.fileName: t2])
                let layoutsToRender: [ClipLayout] = [.screenWithFace, .screenWithCard, .sideBySide, .splitFiftyFifty, .faceFramed, .faceWithScreen]
                for layout in layoutsToRender {
                    var style = proj.style
                    style.layout = layout
                    style.background = "sand"
                    style.shadow = true
                    style.captionsEnabled = true
                    let gen = AVAssetImageGenerator(asset: video.composition)
                    gen.videoComposition = video.videoComposition(style: style, captions: cues, renderSize: EditedVideo.canvas)
                    gen.requestedTimeToleranceBefore = .zero
                    gen.requestedTimeToleranceAfter = .zero
                    if let img = try? await gen.image(at: CMTime(seconds: 1.55, preferredTimescale: 600)).image {
                        let png = output.appendingPathComponent("layout-\(layout.rawValue).png")
                        Usage.writePNG(img, to: png)
                        log.note("rendered \(layout.rawValue) -> \(png.path)")
                    } else {
                        log.note("FAIL: could not render \(layout.rawValue)")
                    }
                }
                // Render before/after Auto-Zoom frames at t=1.45s (click peak on Clip 1)
                for enabled in [false, true] {
                    var zStyle = proj.style
                    zStyle.layout = .screenWithFace
                    zStyle.background = "sand"
                    zStyle.shadow = true
                    zStyle.captionsEnabled = true
                    zStyle.autoZoomEnabled = enabled
                    zStyle.autoZoomStrength = .medium
                    zStyle.autoZoomBehavior = .steady
                    let gen = AVAssetImageGenerator(asset: video.composition)
                    gen.videoComposition = video.videoComposition(style: zStyle, captions: cues, renderSize: EditedVideo.canvas)
                    gen.requestedTimeToleranceBefore = .zero
                    gen.requestedTimeToleranceAfter = .zero
                    if let img = try? await gen.image(at: CMTime(seconds: 1.45, preferredTimescale: 600)).image {
                        let png = output.appendingPathComponent(enabled ? "autozoom-on.png" : "autozoom-off.png")
                        Usage.writePNG(img, to: png)
                        log.note("rendered autozoom \(enabled ? "on" : "off") -> \(png.path)")
                    }
                }
            }
            try? state.deleteProject()
        }
    }

    private func screenshot(named fileName: String = "editor.png", log: Log) async {
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.title == "Gild" }) else {
            log.note("screenshot \(fileName): no window")
            return
        }
        do {
            let content = try await SCShareableContent.current
            guard let scWindow = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else {
                log.note("screenshot \(fileName): window not found")
                return
            }
            let config = SCStreamConfiguration()
            config.width = Int(window.frame.width * 2)
            config.height = Int(window.frame.height * 2)
            config.showsCursor = false
            let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: scWindow),
                                                                   configuration: config)
            let url = output.appendingPathComponent(fileName)
            Usage.writePNG(image, to: url)
            log.note("screenshot: \(url.path)")
        } catch {
            log.note("screenshot \(fileName) failed: \(error.localizedDescription)")
        }
    }
}

/// A small window the self-tests record instead of the user's screen: a
/// solid colour with a counter that changes every frame (window capture only
/// delivers frames when the content changes).
@MainActor
enum TestWindow {
    private static var window: NSWindow?
    private static var label: NSTextField?
    private static var timer: Timer?
    private static var frame = 0

    /// Shows the window and makes it the recorder's screen source. Returns
    /// its source id, or nil if it cannot be captured (the test must then
    /// stop rather than record the screen).
    static func select(in state: AppState) async -> String? {
        if window == nil {
            let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 640, height: 360),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.title = "Gild self-test"
            window.isReleasedWhenClosed = false
            window.level = .floating  // kept above the editor window, in view
            window.backgroundColor = NSColor(red: 0.1, green: 0.45, blue: 0.3, alpha: 1)
            let label = NSTextField(labelWithString: "0")
            label.font = .monospacedDigitSystemFont(ofSize: 96, weight: .bold)
            label.textColor = .white
            label.frame = NSRect(x: 40, y: 120, width: 560, height: 120)
            window.contentView?.addSubview(label)
            window.orderFrontRegardless()
            self.window = window
            self.label = label
            timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { _ in
                MainActor.assumeIsolated { tick() }
            }
            try? await Task.sleep(for: .milliseconds(500))  // let the window server list it
        }
        guard let window else { return nil }
        await state.refreshSources()
        let id = "window-\(window.windowNumber)"
        guard (try? await CaptureSources.shareableContent())?.windows.contains(where: { $0.windowID == CGWindowID(window.windowNumber) }) == true
        else { return nil }
        if !state.screenChoices.contains(where: { $0.id == id }) {
            state.screenChoices.append(ScreenChoice(id: id, title: "Self-test window"))
        }
        state.selectedScreenID = id
        return id
    }

    private static func tick() {
        frame += 1
        label?.stringValue = "\(frame)"
        label?.frame.origin.x = 40 + CGFloat(frame % 60) * 4
    }
}

/// CPU and memory of this process, for the self-tests.
enum Usage {
    /// Seconds of CPU used by this process so far (user + system).
    static func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1_000_000 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }

    /// Memory footprint in MB (what Activity Monitor shows as Memory).
    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    /// Waits `seconds` and reports the average CPU (percent of one core) and the memory at the end.
    static func measure(seconds: Double) async -> String {
        let cpu = cpuSeconds()
        let start = Date()
        try? await Task.sleep(for: .seconds(seconds))
        let elapsed = Date().timeIntervalSince(start)
        return String(format: "CPU %.1f%% of one core, memory %.0f MB (over %.1f s)", (cpuSeconds() - cpu) / elapsed * 100, footprintMB(), elapsed)
    }

    static func writePNG(_ image: CGImage, to url: URL) {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(destination, image, nil)
        CGImageDestinationFinalize(destination)
    }
}

extension FourCharCode {
    static func string(_ code: FourCharCode) -> String {
        String(bytes: [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }, encoding: .ascii) ?? "?"
    }
}
