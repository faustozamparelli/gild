import AVFoundation
import Observation

/// Plays the edited project in the editor. Rebuilds the composition only when
/// the clips change; a style change just swaps the drawing instructions and
/// audio levels on the current item (no reload, position kept).
@MainActor
@Observable
final class PreviewPlayer {
    /// Full 1080p so Retina previews (fine text, captions, and the corner
    /// watermark) stay razor-sharp and match the exported MP4 pixel for pixel.
    static var renderSize = CGSize(width: 1920, height: 1080)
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
    @ObservationIgnored private var builtWatermarkUnlocked: Bool?
    @ObservationIgnored private var buildTask: Task<Void, Never>?
    @ObservationIgnored private nonisolated(unsafe) var statusObservation: NSKeyValueObservation?
    @ObservationIgnored private nonisolated(unsafe) var itemStatusObservation: NSKeyValueObservation?
    @ObservationIgnored private nonisolated(unsafe) var timeObserver: Any?
    @ObservationIgnored private var isSeeking = false
    @ObservationIgnored private var pendingSeekTime: Double?
    @ObservationIgnored private var seekGeneration: UInt64 = 0
    @ObservationIgnored private var needsReadySeek = false
    @ObservationIgnored private var redrawToggle = false
    @ObservationIgnored private var lastSeekCMTime: CMTime?

    init() {
        player.actionAtItemEnd = .pause
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.isPlaying, !self.isSeeking else { return }
                let seconds = time.seconds
                guard seconds.isFinite else { return }
                self.time = seconds
            }
        }
        statusObservation = player.observe(\.timeControlStatus) { [weak self] player, _ in
            let playing = player.timeControlStatus != .paused
            DispatchQueue.main.async { self?.isPlaying = playing }
        }
    }

    deinit {
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
        }
        statusObservation?.invalidate()
        itemStatusObservation?.invalidate()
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
    func show(project: Project, store: ProjectStore, captions: [CaptionCue]? = nil) {
        show(clips: project.editedClips,
             style: project.style,
             folder: store.clipsFolder(for: project.id),
             captions: captions)
    }

    /// Shows the edited video of `clips` with `style` and optional `captions`.
    func show(clips: [Clip], style: VideoStyle, folder: URL, captions: [CaptionCue]? = nil) {
        let resolvedCaptions: [CaptionCue]
        if !style.captionsEnabled {
            resolvedCaptions = []
        } else if let captions {
            resolvedCaptions = captions
        } else {
            let transcripts = CaptionBuilder.loadTranscripts(for: clips, projectFolder: folder.deletingLastPathComponent())
            resolvedCaptions = CaptionBuilder.build(clips: clips, transcripts: transcripts)
        }

        let watermarkUnlocked = WatermarkLicense.isUnlockedSnapshot
        if let builtClips, Self.hasSameTimeline(clips, builtClips), folder == builtFolder {
            guard clips != builtClips || style != builtStyle || resolvedCaptions != builtCaptions || watermarkUnlocked != builtWatermarkUnlocked else { return }
            let nonPlaybackOnly = clips == builtClips
                && resolvedCaptions == builtCaptions
                && watermarkUnlocked == builtWatermarkUnlocked
                && Self.hasSamePlaybackStyle(style, builtStyle)
            let audioOnly = clips == builtClips
                && resolvedCaptions == builtCaptions
                && watermarkUnlocked == builtWatermarkUnlocked
                && Self.hasSameVisualStyle(style, builtStyle)
            // While a rebuild runs, it picks up these clips, style, and captions when it finishes.
            self.builtClips = clips
            builtStyle = style
            builtCaptions = resolvedCaptions
            builtWatermarkUnlocked = watermarkUnlocked
            if nonPlaybackOnly { return }
            guard buildTask == nil, var video, let item = player.currentItem else { return }
            if audioOnly {
                item.audioMix = video.audioMix(style: style)
                return
            }
            video.updateClipOverrides(clips)
            self.video = video
            item.videoComposition = video.videoComposition(
                style: style,
                captions: resolvedCaptions,
                renderSize: Self.renderSize,
                decodeAllTracks: true
            )
            item.audioMix = video.audioMix(style: style)
            if !isPlaying { redrawPausedFrame() }  // redraw the paused frame
            return
        }
        builtClips = clips
        builtStyle = style
        builtFolder = folder
        builtCaptions = resolvedCaptions
        builtWatermarkUnlocked = watermarkUnlocked
        buildTask?.cancel()
        guard !clips.isEmpty else {
            clear()
            return
        }
        buildTask = Task { [self] in
            do {
                var video = try await EditedVideo.build(clips: clips, folder: folder)
                guard !Task.isCancelled else { return }
                if let latestClips = builtClips { video.updateClipOverrides(latestClips) }
                let style = builtStyle ?? style  // the latest, if it changed meanwhile
                let currentCaptions = builtCaptions
                let item = AVPlayerItem(asset: video.composition)
                item.videoComposition = video.videoComposition(
                    style: style,
                    captions: currentCaptions,
                    renderSize: Self.renderSize,
                    decodeAllTracks: true
                )
                item.audioMix = video.audioMix(style: style)
                if video.hasSpeedChanges {
                    item.audioTimePitchAlgorithm = .timeDomain
                }
                let keep = time
                self.video = video
                self.buildTask = nil
                resetSeekState()
                itemStatusObservation?.invalidate()
                needsReadySeek = true
                player.replaceCurrentItem(with: item)
                duration = video.duration
                error = nil
                let targetTime = min(keep, duration)
                self.time = targetTime
                itemStatusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] observedItem, _ in
                    let status = observedItem.status
                    DispatchQueue.main.async {
                        guard let self, self.player.currentItem === observedItem else { return }
                        if status == .readyToPlay, self.needsReadySeek {
                            self.needsReadySeek = false
                            // Queues behind the first seek if that one is still running.
                            self.seek(to: self.time)
                        }
                    }
                }
                if item.status == .readyToPlay, needsReadySeek {
                    needsReadySeek = false
                }
                performSeek(to: targetTime)
            } catch {
                guard !(Task.isCancelled || error is CancellationError) else { return }
                self.buildTask = nil
                self.builtClips = nil
                self.error = "Cannot play the project: \(error.localizedDescription)"
            }
        }
    }

    func clear() {
        buildTask?.cancel()
        buildTask = nil
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        needsReadySeek = false
        resetSeekState()
        player.replaceCurrentItem(with: nil)
        video = nil
        builtClips = nil
        builtStyle = nil
        builtFolder = nil
        builtCaptions = []
        builtWatermarkUnlocked = nil
        time = 0
        duration = 0
    }

    func togglePlay() {
        if isPlaying {
            player.pause()
        } else {
            guard player.currentItem != nil else { return }
            let playerSeconds = player.currentTime().seconds
            let current = playerSeconds.isFinite ? max(time, playerSeconds) : time
            if current >= duration - 0.05 { seek(to: 0) }
            player.play()
        }
    }

    func pause() { player.pause() }

    /// Frames the player dropped so far (from the item's access log).
    var droppedFrames: Int {
        player.currentItem?.accessLog()?.events.reduce(0) { $0 + max(0, $1.numberOfDroppedVideoFrames) } ?? 0
    }

    func seek(to seconds: Double) {
        guard seconds.isFinite else { return }
        let target = max(0, min(seconds, duration))
        time = target
        if isSeeking {
            pendingSeekTime = target
            return
        }
        performSeek(to: target)
    }

    private func performSeek(to target: Double) {
        guard player.currentItem != nil else {
            isSeeking = false
            pendingSeekTime = nil
            return
        }
        let targetCMTime = EditedVideo.time(target)
        lastSeekCMTime = targetCMTime
        isSeeking = true
        let gen = seekGeneration
        player.seek(to: targetCMTime, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self, self.seekGeneration == gen else { return }
                if finished, self.player.currentItem?.status == .readyToPlay {
                    self.needsReadySeek = false
                }
                if let next = self.pendingSeekTime {
                    self.pendingSeekTime = nil
                    self.performSeek(to: next)
                } else {
                    self.isSeeking = false
                }
            }
        }
    }

    /// Forces `AVPlayer` to re-render the paused frame after swapping
    /// `videoComposition` by nudging the seek target by ±1 timescale tick
    /// (`1 / 60_000` s) without changing `self.time`, preventing identical-time
    /// seeks from being coalesced as no-ops.
    private func redrawPausedFrame() {
        guard player.currentItem != nil else { return }
        let base = EditedVideo.time(max(0, min(time, duration)))
        let maxTime = EditedVideo.time(max(0, duration))
        let oneTick = CMTime(value: 1, timescale: 60_000)
        let plus = min(base + oneTick, maxTime)
        let minus = max(base - oneTick, .zero)
        redrawToggle.toggle()
        let firstChoice = redrawToggle ? plus : minus
        let secondChoice = redrawToggle ? minus : plus
        let reference = lastSeekCMTime ?? player.currentTime()
        let target: CMTime
        if firstChoice != reference {
            target = firstChoice
        } else if secondChoice != reference {
            target = secondChoice
        } else {
            target = base
        }
        lastSeekCMTime = target
        isSeeking = true
        pendingSeekTime = nil
        seekGeneration &+= 1
        let gen = seekGeneration
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self, self.seekGeneration == gen else { return }
                if finished, self.player.currentItem?.status == .readyToPlay {
                    self.needsReadySeek = false
                }
                if let next = self.pendingSeekTime {
                    self.pendingSeekTime = nil
                    self.performSeek(to: next)
                } else {
                    self.isSeeking = false
                }
            }
        }
    }

    private func resetSeekState() {
        seekGeneration &+= 1
        isSeeking = false
        pendingSeekTime = nil
        lastSeekCMTime = nil
    }

    private static func hasSamePlaybackStyle(_ a: VideoStyle, _ b: VideoStyle?) -> Bool {
        guard let b else { return false }
        var lhs = a
        var rhs = b
        lhs.defaultSpeed = 1
        rhs.defaultSpeed = 1
        return lhs == rhs
    }

    private static func hasSameVisualStyle(_ a: VideoStyle, _ b: VideoStyle?) -> Bool {
        guard let b else { return false }
        var lhs = a
        var rhs = b
        lhs.microphoneVolume = 0
        lhs.systemVolume = 0
        lhs.microphoneMuted = false
        lhs.systemMuted = false
        lhs.defaultSpeed = 1
        rhs.microphoneVolume = 0
        rhs.systemVolume = 0
        rhs.microphoneMuted = false
        rhs.systemMuted = false
        rhs.defaultSpeed = 1
        return lhs == rhs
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
