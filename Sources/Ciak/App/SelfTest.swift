import AppKit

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

    func run() async {
        var log: [String] = []
        func note(_ line: String) { log.append(line) }

        state.newProject()
        state.mode = mode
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
