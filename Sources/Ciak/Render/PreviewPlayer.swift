import AVFoundation
import Observation

/// Plays the edited project in the editor. Rebuilds the composition only when
/// the clips change; a style change just swaps the drawing instructions and
/// audio levels on the current item (no reload, position kept).
@MainActor
@Observable
final class PreviewPlayer {
    /// Drawn smaller than the export (same picture, scaled): the preview is
    /// at most ~1000 points wide on screen, and this halves the pixels drawn.
    static var renderSize = CGSize(width: 1280, height: 720)
    @ObservationIgnored let player = AVPlayer()
    /// Playhead, in seconds of the edited video. Not observed: it changes 30
    /// times a second while playing, so the playhead and time label get it
    /// through `addTimeListener` and draw it on layers without SwiftUI.
    @ObservationIgnored private(set) var time: Double = 0 {
        didSet { timeListeners.values.forEach { $0(time) } }
    }
    @ObservationIgnored private var timeListeners: [UUID: (Double) -> Void] = [:]
    private(set) var duration: Double = 0
    private(set) var isPlaying = false
    private(set) var error: String?

    @ObservationIgnored private var video: EditedVideo?
    @ObservationIgnored private var builtClips: [Clip]?
    @ObservationIgnored private var builtStyle: VideoStyle?
    @ObservationIgnored private var builtFolder: URL?
    @ObservationIgnored private var buildTask: Task<Void, Never>?
    @ObservationIgnored private var statusObservation: NSKeyValueObservation?
    @ObservationIgnored private var timeObserver: Any?

    init() {
        player.actionAtItemEnd = .pause
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.isPlaying else { return }
                self.time = time.seconds
            }
        }
        statusObservation = player.observe(\.timeControlStatus) { [weak self] player, _ in
            let playing = player.timeControlStatus != .paused
            DispatchQueue.main.async { self?.isPlaying = playing }
        }
    }

    /// Calls `listener` with the playhead time now and whenever it moves.
    func addTimeListener(_ listener: @escaping (Double) -> Void) -> UUID {
        let id = UUID()
        timeListeners[id] = listener
        listener(time)
        return id
    }

    func removeTimeListener(_ id: UUID) { timeListeners[id] = nil }

    /// Shows the edited video of `clips` with `style`.
    func show(clips: [Clip], style: VideoStyle, folder: URL) {
        if clips == builtClips, folder == builtFolder {
            guard style != builtStyle else { return }
            // While a rebuild runs, it picks up this style when it finishes.
            builtStyle = style
            guard let video, let item = player.currentItem else { return }
            item.videoComposition = video.videoComposition(style: style, renderSize: Self.renderSize)
            item.audioMix = video.audioMix(style: style)
            if !isPlaying { seek(to: time) }  // redraw the paused frame
            return
        }
        builtClips = clips
        builtStyle = style
        builtFolder = folder
        buildTask?.cancel()
        guard !clips.isEmpty else {
            clear()
            return
        }
        buildTask = Task {
            do {
                let video = try await EditedVideo.build(clips: clips, folder: folder)
                guard !Task.isCancelled else { return }
                let style = builtStyle ?? style  // the latest, if it changed meanwhile
                let item = AVPlayerItem(asset: video.composition)
                item.videoComposition = video.videoComposition(style: style, renderSize: Self.renderSize)
                item.audioMix = video.audioMix(style: style)
                item.audioTimePitchAlgorithm = .spectral
                let keep = time
                self.video = video
                player.replaceCurrentItem(with: item)
                duration = video.duration
                error = nil
                seek(to: min(keep, duration))
            } catch {
                self.error = "Cannot play the project: \(error.localizedDescription)"
            }
        }
    }

    func clear() {
        buildTask?.cancel()
        player.replaceCurrentItem(with: nil)
        video = nil
        builtClips = nil
        time = 0
        duration = 0
    }

    func togglePlay() {
        if isPlaying {
            player.pause()
        } else {
            guard player.currentItem != nil else { return }
            if time >= duration - 0.05 { seek(to: 0) }
            player.play()
        }
    }

    func pause() { player.pause() }

    /// Frames the player dropped so far (from the item's access log).
    var droppedFrames: Int {
        player.currentItem?.accessLog()?.events.reduce(0) { $0 + max(0, $1.numberOfDroppedVideoFrames) } ?? 0
    }

    func seek(to seconds: Double) {
        let target = max(0, min(seconds, duration))
        time = target
        player.seek(to: EditedVideo.time(target), toleranceBefore: .zero, toleranceAfter: .zero)
    }
}
