import CoreGraphics
import CoreMedia
import Foundation

/// One recorded mouse sample. `t` is seconds from clip start; `x` and `y`
/// are normalized `0...1` (top-left origin) within the captured screen rect.
struct CursorSample: Codable, Hashable, Sendable {
    var t: Double
    var x: Float
    var y: Float
    var clicked: Bool
}

/// A clip's recorded mouse trajectory and clicks, stored as a sidecar file
/// `<project folder>/cursor/<clip file name without extension>.json`.
struct CursorTrack: Codable, Hashable, Sendable {
    static let currentFormatVersion = 1

    var formatVersion: Int = CursorTrack.currentFormatVersion
    var clipFileName: String
    var samples: [CursorSample]
}

enum CursorFiles {
    static func folder(projectFolder: URL) -> URL {
        projectFolder.appendingPathComponent("cursor", isDirectory: true)
    }

    static func url(clipFileName: String, projectFolder: URL) -> URL {
        let name = (clipFileName as NSString).deletingPathExtension + ".json"
        return folder(projectFolder: projectFolder).appendingPathComponent(name)
    }

    static func read(_ url: URL) -> CursorTrack? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let track = try? JSONDecoder().decode(CursorTrack.self, from: data),
              track.formatVersion == CursorTrack.currentFormatVersion else { return nil }
        return track
    }

    /// Creates `cursor/` if needed, but never the project folder: a project
    /// deleted meanwhile (after export) is not brought back.
    static func write(_ track: CursorTrack, to url: URL) throws {
        let folder = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(track).write(to: url, options: .atomic)
    }
}

/// Polls mouse position and left/right clicks at 30 Hz during a screen clip
/// without requiring Accessibility permissions, then writes a `CursorTrack`
/// JSON sidecar on finish.
final class CursorRecorder {
    private let captureBounds: CGRect
    private let clipFileName: String
    private let startHostTime: Double
    private let sidecarURL: URL
    private let queue = DispatchQueue(label: "dev.ciak.cursor", qos: .utility)

    // Queue-owned state.
    private var timer: DispatchSourceTimer?
    private var samples: [CursorSample] = []
    private var wasLeftDown = false
    private var wasRightDown = false
    private var stopped = false

    init(captureBounds: CGRect, clipFileName: String, startHostTime: Double, sidecarURL: URL) {
        self.captureBounds = captureBounds
        self.clipFileName = clipFileName
        self.startHostTime = startHostTime
        self.sidecarURL = sidecarURL
    }

    deinit {
        timer?.cancel()
    }

    func start() {
        queue.async { [weak self] in
            guard let self, !self.stopped, self.timer == nil else { return }
            // Seed button state so a button already held down when recording
            // begins (e.g. clicking the Record button) does not log a click.
            self.wasLeftDown = CGEventSource.buttonState(.combinedSessionState, button: .left)
            self.wasRightDown = CGEventSource.buttonState(.combinedSessionState, button: .right)

            let source = DispatchSource.makeTimerSource(queue: self.queue)
            source.schedule(deadline: .now(), repeating: 1.0 / 30.0, leeway: .milliseconds(5))
            source.setEventHandler { [weak self] in
                self?.pollSample()
            }
            self.timer = source
            source.resume()
        }
    }

    func finish() {
        queue.async { [self] in
            guard !stopped else { return }
            stopped = true
            timer?.cancel()
            timer = nil
            guard !samples.isEmpty else { return }
            let track = CursorTrack(clipFileName: clipFileName, samples: samples)
            try? CursorFiles.write(track, to: sidecarURL)
        }
    }

    func cancel() {
        queue.async { [self] in
            guard !stopped else { return }
            stopped = true
            timer?.cancel()
            timer = nil
            samples.removeAll()
        }
    }

    private func pollSample() {
        guard !stopped else { return }
        let t = max(0, CaptureEngine.hostNow.seconds - startHostTime)

        let isLeftDown = CGEventSource.buttonState(.combinedSessionState, button: .left)
        let isRightDown = CGEventSource.buttonState(.combinedSessionState, button: .right)
        let clicked = (!wasLeftDown && isLeftDown) || (!wasRightDown && isRightDown)
        wasLeftDown = isLeftDown
        wasRightDown = isRightDown

        guard let loc = CGEvent(source: nil)?.location else { return }
        let rawX = (loc.x - captureBounds.minX) / max(captureBounds.width, 1)
        let rawY = (loc.y - captureBounds.minY) / max(captureBounds.height, 1)

        // Ignore cursor positions and clicks outside the captured screen/window bounds.
        guard rawX >= -0.02 && rawX <= 1.02 && rawY >= -0.02 && rawY <= 1.02 else { return }

        let x = Float(min(max(rawX, 0), 1))
        let y = Float(min(max(rawY, 0), 1))

        if let last = samples.last, !clicked {
            let moved = hypot(x - last.x, y - last.y)
            if moved < 0.003 && (t - last.t) < 0.25 {
                return
            }
        }
        samples.append(CursorSample(t: t, x: x, y: y, clicked: clicked))
    }
}
