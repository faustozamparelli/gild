import AVFoundation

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
    }

    let composition: AVComposition
    let parts: [Part]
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
                              hasScreen: sources[.screen] != nil, hasCamera: sources[.camera] != nil))
        }
        // Every track must reach the end so the drawing instructions cover the whole video.
        if let video = tracks[.screen] ?? tracks[.camera] {
            let end = video.segments.last?.timeMapping.target.end ?? .zero
            if end < cursor { video.insertEmptyTimeRange(CMTimeRange(start: end, end: cursor)) }
        }
        // The player and the export get an immutable copy; audio levels refer to its tracks.
        let copy = composition.copy() as! AVComposition
        return EditedVideo(composition: copy, parts: parts,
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

    /// Drawing instructions for `style` at `renderSize` (the canvas, or a
    /// smaller size for a lighter preview; everything scales).
    func videoComposition(style: VideoStyle, renderSize: CGSize = EditedVideo.canvas) -> AVVideoComposition {
        let video = AVMutableVideoComposition()
        video.customVideoCompositorClass = Compositor.self
        video.frameDuration = CMTime(value: 1, timescale: Self.frameRate)
        video.renderSize = renderSize
        video.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        video.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        video.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        video.instructions = parts.map { part in
            FrameInstruction(timeRange: part.timeRange,
                             layout: (part.layout ?? style.layout).resolved(hasScreen: part.hasScreen, hasCamera: part.hasCamera),
                             screenTrackID: part.hasScreen ? screenTrackID : nil,
                             cameraTrackID: part.hasCamera ? cameraTrackID : nil,
                             style: style)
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
