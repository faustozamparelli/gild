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
    @ObservationIgnored private var builtCaptions: [CaptionCue] = []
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

    /// Shows the edited video of `project` with optional prebuilt `captions`.
    func show(project: Project, store: ProjectStore, captions: [CaptionCue] = []) {
        show(clips: project.editedClips,
             style: project.style,
             folder: store.clipsFolder(for: project.id),
             captions: captions)
    }

    /// Shows the edited video of `clips` with `style` and optional `captions`.
    func show(clips: [Clip], style: VideoStyle, folder: URL, captions: [CaptionCue] = []) {
        let resolvedCaptions: [CaptionCue]
        if !style.captionsEnabled {
            resolvedCaptions = []
        } else if !captions.isEmpty {
            resolvedCaptions = captions
        } else {
            let transcripts = CaptionBuilder.loadTranscripts(for: clips, projectFolder: folder.deletingLastPathComponent())
            resolvedCaptions = CaptionBuilder.build(clips: clips, transcripts: transcripts)
        }

        if let builtClips, Self.hasSameTimeline(clips, builtClips), folder == builtFolder {
            guard clips != builtClips || style != builtStyle || resolvedCaptions != builtCaptions else { return }
            // While a rebuild runs, it picks up these clips, style, and captions when it finishes.
            self.builtClips = clips
            builtStyle = style
            builtCaptions = resolvedCaptions
            guard buildTask == nil, var video, let item = player.currentItem else { return }
            video.updateClipOverrides(clips)
            self.video = video
            item.videoComposition = video.videoComposition(style: style, captions: resolvedCaptions, renderSize: Self.renderSize)
            item.audioMix = video.audioMix(style: style)
            if !isPlaying { seek(to: time) }  // redraw the paused frame
            return
        }
        builtClips = clips
        builtStyle = style
        builtFolder = folder
        builtCaptions = resolvedCaptions
        buildTask?.cancel()
        guard !clips.isEmpty else {
            clear()
            return
        }
        buildTask = Task {
            do {
                var video = try await EditedVideo.build(clips: clips, folder: folder)
                guard !Task.isCancelled else { return }
                if let latestClips = builtClips { video.updateClipOverrides(latestClips) }
                let style = builtStyle ?? style  // the latest, if it changed meanwhile
                let currentCaptions = builtCaptions
                let item = AVPlayerItem(asset: video.composition)
                item.videoComposition = video.videoComposition(style: style, captions: currentCaptions, renderSize: Self.renderSize)
                item.audioMix = video.audioMix(style: style)
                item.audioTimePitchAlgorithm = .spectral
                let keep = time
                self.video = video
                self.buildTask = nil
                player.replaceCurrentItem(with: item)
                duration = video.duration
                error = nil
                seek(to: min(keep, duration))
            } catch {
                guard !Task.isCancelled else { return }
                self.buildTask = nil
                self.error = "Cannot play the project: \(error.localizedDescription)"
            }
        }
    }

    func clear() {
        buildTask?.cancel()
        buildTask = nil
        player.replaceCurrentItem(with: nil)
        video = nil
        builtClips = nil
        builtStyle = nil
        builtFolder = nil
        builtCaptions = []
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

    private static func hasSameTimeline(_ a: [Clip], _ b: [Clip]) -> Bool {
        guard a.count == b.count else { return false }
        return zip(a, b).allSatisfy { lhs, rhs in
            lhs.fileName == rhs.fileName &&
            lhs.tracks == rhs.tracks &&
            lhs.duration == rhs.duration &&
            lhs.trimIn == rhs.trimIn &&
            lhs.trimOut == rhs.trimOut &&
            lhs.cuts == rhs.cuts &&
            lhs.speed == rhs.speed
        }
    }
}
