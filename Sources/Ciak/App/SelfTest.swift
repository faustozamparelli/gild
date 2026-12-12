import AppKit
import AVFoundation
import ScreenCaptureKit

/// `--selftest <seconds> [--selftest-mode=face|faceAndScreen|screen]`:
/// records into a new project (Face + Screen unless a mode is given) two clips of `seconds / 2` with a pause/resume
/// between them, then a third clip discarded while recording and a fourth
/// discarded right after pausing (while its file is still being finished),
/// stops, writes a report to `~/Library/Application Support/Ciak/selftest.log`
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
/// `--selftest-export --selftest-out=<dir>`: records two Face + Screen clips
/// (3 s each, with a pause), splits clip 1 in the middle (first half Face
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

        // Trims at a clip's edge, or with the playhead in another clip, change nothing.
        await waitForPreview()
        try? await Task.sleep(for: .milliseconds(500))
        let before = state.project?.clips
        editor.selectedClipID = first.id
        editor.player.seek(to: 0)
        editor.trimAtPlayhead(keepAfter: false)
        editor.selectedClipID = second.id
        editor.player.seek(to: first.editedDuration / 2)  // inside clip 1
        editor.trimAtPlayhead(keepAfter: true)
        editor.player.seek(to: editor.player.duration)
        editor.trimAtPlayhead(keepAfter: false)
        check(state.project?.clips == before && !(state.project?.editedClips.contains { $0.editedDuration <= 0 } ?? true),
              "trims at the edges keep every clip")
        // A real trim with the playhead in another clip trims the selected one.
        editor.selectedClipID = second.id
        editor.player.seek(to: first.editedDuration / 2)
        editor.trimAtPlayhead(keepAfter: false)
        check(state.project?.clips == before, "end trim with the playhead before the selected clip does nothing")
        editor.selectedClipID = nil
    }

    private func waitForPreview() async {
        for _ in 0..<100 where editor.player.duration == 0 { try? await Task.sleep(for: .milliseconds(50)) }
    }

    func runExport() async {
        let log = Log()
        defer { log.write(); NSApp.terminate(nil) }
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

    private func screenshot(log: Log) async {
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.title == "Gild" }) else {
            log.note("screenshot: no window")
            return
        }
        do {
            let content = try await SCShareableContent.current
            guard let scWindow = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else {
                log.note("screenshot: window not found")
                return
            }
            let config = SCStreamConfiguration()
            config.width = Int(window.frame.width * 2)
            config.height = Int(window.frame.height * 2)
            config.showsCursor = false
            let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: scWindow),
                                                                   configuration: config)
            Usage.writePNG(image, to: output.appendingPathComponent("editor.png"))
            log.note("screenshot: \(output.appendingPathComponent("editor.png").path)")
        } catch {
            log.note("screenshot failed: \(error.localizedDescription)")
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
