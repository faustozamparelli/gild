import AVFoundation

struct CaptionWord: Equatable, Hashable, Sendable {
    let text: String
    let start: Double   // edited composition seconds
    let end: Double     // edited composition seconds
}

struct CaptionCue: Equatable, Hashable, Sendable {
    let start: Double
    let end: Double
    let words: [CaptionWord]
    var text: String { words.map(\.text).joined(separator: " ") }
}

/// Maps clip transcripts onto edited composition time and groups words into
/// short, readable on-screen caption cues.
enum CaptionBuilder {
    static func loadTranscripts(for project: Project, store: ProjectStore) -> [String: ClipTranscript] {
        loadTranscripts(for: project.editedClips, projectFolder: store.folder(for: project.id))
    }

    static func loadTranscripts(for clips: [Clip], projectFolder: URL) -> [String: ClipTranscript] {
        var result: [String: ClipTranscript] = [:]
        for clip in clips where result[clip.fileName] == nil {
            let url = TranscriptFiles.url(clipFileName: clip.fileName, projectFolder: projectFolder)
            if let transcript = TranscriptFiles.read(url) {
                result[clip.fileName] = transcript
            }
        }
        return result
    }

    static func build(project: Project, transcripts: [String: ClipTranscript]) -> [CaptionCue] {
        build(clips: project.editedClips, transcripts: transcripts)
    }

    static func build(clips: [Clip], transcripts: [String: ClipTranscript]) -> [CaptionCue] {
        var cues: [CaptionCue] = []
        var clipStart = 0.0

        for clip in clips {
            let clipDuration = clip.editedDuration
            guard clipDuration > 0 else { continue }
            let clipEnd = clipStart + clipDuration
            defer { clipStart = clipEnd }

            guard let transcript = transcripts[clip.fileName] else { continue }

            var mappedWords: [CaptionWord] = []
            for w in transcript.words {
                let trimmed = w.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let mid = (w.start + w.end) / 2
                guard clip.plays(mid) else { continue }
                let ws = max(clipStart, min(clipEnd, clipStart + clip.editedOffset(ofSourceTime: max(w.start, clip.trimIn))))
                let we = max(clipStart, min(clipEnd, clipStart + clip.editedOffset(ofSourceTime: min(w.end, clip.playEnd))))
                let safeEnd = min(clipEnd, max(we, ws + 0.04))
                guard safeEnd > ws else { continue }
                mappedWords.append(CaptionWord(text: trimmed, start: ws, end: safeEnd))
            }
            guard !mappedWords.isEmpty else { continue }

            var groups: [[CaptionWord]] = []
            var current: [CaptionWord] = []
            var currentChars = 0

            for word in mappedWords {
                if let last = current.last {
                    let gap = word.start - last.end
                    let prevEndedSentence = last.text.last.map { ".?!".contains($0) } ?? false
                    let nextChars = currentChars + 1 + word.text.count
                    if current.count >= 6 || nextChars > 38 || gap > 0.55 || (prevEndedSentence && current.count >= 2) {
                        groups.append(current)
                        current = []
                        currentChars = 0
                    }
                }
                currentChars = current.isEmpty ? word.text.count : currentChars + 1 + word.text.count
                current.append(word)
            }
            if !current.isEmpty { groups.append(current) }

            for index in groups.indices {
                let words = groups[index]
                let start = words.first!.start
                let rawEnd = words.last!.end
                let nextStart = (index + 1 < groups.count) ? groups[index + 1].first!.start : clipEnd
                let gap = max(0, nextStart - rawEnd)
                let end = min(clipEnd, rawEnd + min(0.25, gap))
                cues.append(CaptionCue(start: start, end: end, words: words))
            }
        }

        return cues
    }
}

/// The edited project as one playable asset: the kept parts of every clip
/// laid end to end (speed changes applied), with the per-clip drawing
/// instructions and the audio levels. Built by `EditedVideo.build`, played
/// by the preview and written by the export, so both show the same video.
///
/// The composition has at most one track per source (screen, camera, system
/// audio, microphone); a clip without a source leaves a gap in that track.
struct EditedVideo {
    static let canvas = CGSize(width: 1920, height: 1080)
    static let frameRate: Int32 = 30

    /// One clip's place in the composition.
    struct Part {
        var timeRange: CMTimeRange
        /// The clip's own layout; `nil` uses the style's.
        var layout: ClipLayout?
        var hasScreen: Bool
        var hasCamera: Bool
        var clip: Clip
    }

    let composition: AVComposition
    var parts: [Part]
    var clips: [Clip]
    let folder: URL
    let screenTrackID: CMPersistentTrackID?
    let cameraTrackID: CMPersistentTrackID?
    let systemTrack: AVCompositionTrack?
    let microphoneTrack: AVCompositionTrack?

    var duration: Double { composition.duration.seconds }

    static func time(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 60_000) }

    /// Builds the composition of `clips` (files in `folder`). Clips without
    /// any playable part are skipped.
    static func build(clips: [Clip], folder: URL) async throws -> EditedVideo {
        let composition = AVMutableComposition()
        var tracks: [TrackRole: AVMutableCompositionTrack] = [:]
        func track(_ role: TrackRole) -> AVMutableCompositionTrack? {
            if let existing = tracks[role] { return existing }
            let made = composition.addMutableTrack(withMediaType: role.isAudio ? .audio : .video,
                                                   preferredTrackID: kCMPersistentTrackID_Invalid)
            tracks[role] = made
            return made
        }

        var cursor = CMTime.zero
        var parts: [Part] = []
        // A track refers to its asset weakly: keep the assets alive while inserting.
        var assets: [String: AVURLAsset] = [:]
        for clip in clips {
            let ranges = clip.keptRanges
            guard !ranges.isEmpty else { continue }
            let asset = assets[clip.fileName] ?? AVURLAsset(url: folder.appendingPathComponent(clip.fileName))
            assets[clip.fileName] = asset
            let sources = try await sourceTracks(of: clip, in: asset)
            let start = cursor
            for range in ranges {
                let source = CMTimeRange(start: time(range.start), end: time(range.end))
                for (role, (assetTrack, available)) in sources {
                    let piece = source.intersection(available)
                    guard piece.duration > .zero, let target = track(role) else { continue }
                    let at = cursor + (piece.start - source.start)
                    let end = target.segments.last?.timeMapping.target.end ?? .zero
                    if end < at { target.insertEmptyTimeRange(CMTimeRange(start: end, end: at)) }
                    try target.insertTimeRange(piece, of: assetTrack, at: at)
                }
                var length = source.duration
                if clip.speed != 1 {
                    let scaled = time(range.duration / clip.speed)
                    composition.scaleTimeRange(CMTimeRange(start: cursor, duration: length), toDuration: scaled)
                    length = scaled
                }
                cursor = cursor + length
            }
            parts.append(Part(timeRange: CMTimeRange(start: start, end: cursor), layout: clip.layoutOverride,
                              hasScreen: sources[.screen] != nil, hasCamera: sources[.camera] != nil, clip: clip))
        }
        // Every track must reach the end so the drawing instructions cover the whole video.
        if let video = tracks[.screen] ?? tracks[.camera] {
            let end = video.segments.last?.timeMapping.target.end ?? .zero
            if end < cursor { video.insertEmptyTimeRange(CMTimeRange(start: end, end: cursor)) }
        }
        // The player and the export get an immutable copy; audio levels refer to its tracks.
        let copy = composition.copy() as! AVComposition
        return EditedVideo(composition: copy, parts: parts, clips: clips, folder: folder,
                           screenTrackID: tracks[.screen]?.trackID, cameraTrackID: tracks[.camera]?.trackID,
                           systemTrack: tracks[.systemAudio].flatMap { copy.track(withTrackID: $0.trackID) },
                           microphoneTrack: tracks[.microphone].flatMap { copy.track(withTrackID: $0.trackID) })
    }

    /// The clip's tracks by role, with the time range each covers. Track IDs
    /// follow the order of `clip.tracks` (1, 2, ...).
    private static func sourceTracks(of clip: Clip, in asset: AVURLAsset) async throws -> [TrackRole: (AVAssetTrack, CMTimeRange)] {
        let assetTracks = try await asset.load(.tracks)
        var result: [TrackRole: (AVAssetTrack, CMTimeRange)] = [:]
        for (index, role) in clip.tracks.enumerated() {
            guard let track = assetTracks.first(where: { $0.trackID == CMPersistentTrackID(index + 1) }),
                  track.mediaType == (role.isAudio ? .audio : .video) else { continue }
            result[role] = (track, try await track.load(.timeRange))
        }
        return result
    }

    /// Updates per-clip overrides (such as layout and auto-zoom) in place when
    /// the timeline structure (`keptRanges`, `speed`, `fileName`, `tracks`) is unchanged.
    mutating func updateClipOverrides(_ newClips: [Clip]) {
        clips = newClips
        let playable = newClips.filter { !$0.keptRanges.isEmpty }
        guard playable.count == parts.count else { return }
        for (index, clip) in playable.enumerated() {
            parts[index].layout = clip.layoutOverride
            parts[index].clip = clip
        }
    }

    /// Drawing instructions for `style` at `renderSize` (the canvas, or a
    /// smaller size for a lighter preview; everything scales).
    func videoComposition(style: VideoStyle, captions: [CaptionCue] = [],
                          cursorTracks: [String: CursorTrack]? = nil,
                          renderSize: CGSize = EditedVideo.canvas) -> AVVideoComposition {
        let video = AVMutableVideoComposition()
        video.customVideoCompositorClass = Compositor.self
        video.frameDuration = CMTime(value: 1, timescale: Self.frameRate)
        video.renderSize = renderSize
        video.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        video.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        video.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        let activeCaptions = style.captionsEnabled ? captions : []
        let needsAutoZoom = parts.contains { $0.hasScreen && ($0.clip.autoZoomOverride ?? style.autoZoomEnabled) }
        let tracks: [String: CursorTrack]
        if let cursorTracks {
            tracks = cursorTracks
        } else if needsAutoZoom {
            tracks = AutoZoomBuilder.loadCursorTracks(for: clips, projectFolder: folder.deletingLastPathComponent())
        } else {
            tracks = [:]
        }
        video.instructions = parts.map { part in
            let resolvedLayout = (part.layout ?? style.layout).resolved(hasScreen: part.hasScreen, hasCamera: part.hasCamera)
            let zoom: AutoZoomTrack? = (part.hasScreen && resolvedLayout.usesScreen)
                ? AutoZoomBuilder.buildPartTrack(
                    clip: part.clip,
                    partStart: part.timeRange.start.seconds,
                    partDuration: part.timeRange.duration.seconds,
                    style: style,
                    cursorTrack: tracks[part.clip.fileName]
                )
                : nil
            return FrameInstruction(timeRange: part.timeRange,
                                    layout: resolvedLayout,
                                    screenTrackID: part.hasScreen ? screenTrackID : nil,
                                    cameraTrackID: part.hasCamera ? cameraTrackID : nil,
                                    style: style,
                                    captions: activeCaptions,
                                    autoZoom: zoom)
        }
        return video
    }

    func audioMix(style: VideoStyle) -> AVAudioMix {
        let mix = AVMutableAudioMix()
        mix.inputParameters = [(systemTrack, style.systemVolume), (microphoneTrack, style.microphoneVolume)]
            .compactMap { track, volume in
                guard let track else { return nil }
                let parameters = AVMutableAudioMixInputParameters(track: track)
                parameters.setVolume(Float(volume), at: .zero)
                return parameters
            }
        return mix
    }
}
