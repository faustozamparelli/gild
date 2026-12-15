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
            let ranges = clip.keptRanges
            let clipDuration = ranges.reduce(0) { $0 + $1.duration } / clip.speed
            guard clipDuration > 0 else { continue }
            let clipEnd = clipStart + clipDuration
            defer { clipStart = clipEnd }

            guard let transcript = transcripts[clip.fileName] else { continue }
            let trimIn = clip.trimIn
            let playEnd = clip.playEnd
            let speed = clip.speed

            var mappedWords: [CaptionWord] = []
            for w in transcript.words {
                let trimmed = w.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let mid = (w.start + w.end) / 2
                guard plays(mid, in: ranges) else { continue }
                let ws = max(clipStart, min(clipEnd, clipStart + editedOffset(of: max(w.start, trimIn), in: ranges, speed: speed)))
                let we = max(clipStart, min(clipEnd, clipStart + editedOffset(of: min(w.end, playEnd), in: ranges, speed: speed)))
                let safeEnd = min(clipEnd, max(we, ws + 0.04))
                guard safeEnd > ws else { continue }
                mappedWords.append(CaptionWord(text: trimmed, start: ws, end: safeEnd))
            }
            guard !mappedWords.isEmpty else { continue }
            mappedWords.sort {
                if $0.start != $1.start { return $0.start < $1.start }
                return $0.end < $1.end
            }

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
                let end = min(clipEnd, min(nextStart, rawEnd + min(0.25, gap)))
                guard end > start + 0.01 else { continue }
                cues.append(CaptionCue(start: start, end: end, words: words))
            }
        }

        return cues
    }

    static func formatSRT(_ cues: [CaptionCue]) -> String {
        guard !cues.isEmpty else { return "" }
        return cues.enumerated().map { index, cue in
            let start = formatSRTTime(cue.start)
            let end = formatSRTTime(max(cue.end, cue.start + 0.001))
            return "\(index + 1)\n\(start) --> \(end)\n\(cue.text)"
        }.joined(separator: "\n\n") + "\n"
    }

    private static func formatSRTTime(_ seconds: Double) -> String {
        let totalMillis = Int((max(0, seconds) * 1000).rounded())
        let hours = totalMillis / 3_600_000
        let minutes = (totalMillis % 3_600_000) / 60_000
        let secs = (totalMillis % 60_000) / 1_000
        let millis = totalMillis % 1_000
        return String(format: "%02d:%02d:%02d,%03d", hours, minutes, secs, millis)
    }

    private static func plays(_ time: Double, in ranges: [ClipRange]) -> Bool {
        ranges.contains { time >= $0.start && time < $0.end }
    }

    private static func editedOffset(of sourceTime: Double, in ranges: [ClipRange], speed: Double) -> Double {
        var offset = 0.0
        for range in ranges {
            if sourceTime < range.end {
                return (offset + max(0, sourceTime - range.start)) / speed
            }
            offset += range.duration
        }
        return offset / speed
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
    let cursorTracks: [String: CursorTrack]
    let screenTrackID: CMPersistentTrackID?
    let cameraTrackID: CMPersistentTrackID?
    let systemTrack: AVCompositionTrack?
    let microphoneTrack: AVCompositionTrack?
    var audioSegmentRanges: [CMTimeRange] = []
    /// Segment indices `i` where `audioSegmentRanges[i]` flows continuously into `i + 1`
    /// (same file, contiguous source time, same speed — e.g. a layout-only split).
    var audioSeamlessBoundaries: Set<Int> = []
    /// The clip each entry of `audioSegmentRanges` comes from (for per-clip mutes).
    var audioSegmentClipIDs: [UUID] = []

    var duration: Double { composition.duration.seconds }
    var hasSpeedChanges: Bool { clips.contains { abs($0.speed - 1.0) > 0.001 } }

    static func time(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 60_000) }

    /// Builds the composition of `clips` (files in `folder`). Clips without
    /// any playable part are skipped.
    static func build(clips: [Clip], folder: URL) async throws -> EditedVideo {
        let projectFolder = folder.deletingLastPathComponent()
        let cursorTracksTask = Task.detached(priority: .userInitiated) {
            AutoZoomBuilder.loadCursorTracks(for: clips, projectFolder: projectFolder)
        }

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
        var audioSegmentRanges: [CMTimeRange] = []
        var audioSeamlessBoundaries: Set<Int> = []
        var audioSegmentClipIDs: [UUID] = []
        var lastSegmentMeta: (fileName: String, sourceEnd: Double, speed: Double)?
        // A track refers to its asset weakly: keep the assets alive while inserting.
        var assets: [String: AVURLAsset] = [:]
        var trackCache: [String: [TrackRole: (AVAssetTrack, CMTimeRange)]] = [:]
        for clip in clips {
            let ranges = clip.keptRanges
            guard !ranges.isEmpty else { continue }
            let asset = assets[clip.fileName] ?? AVURLAsset(url: folder.appendingPathComponent(clip.fileName))
            assets[clip.fileName] = asset
            let sources: [TrackRole: (AVAssetTrack, CMTimeRange)]
            if let cached = trackCache[clip.fileName] {
                sources = cached
            } else {
                let loaded = try await sourceTracks(of: clip, in: asset)
                trackCache[clip.fileName] = loaded
                sources = loaded
            }
            let primaryVideoAvailable = sources[.screen]?.1 ?? sources[.camera]?.1
            let start = cursor
            for range in ranges {
                let requested = CMTimeRange(start: time(range.start), end: time(range.end))
                let effectiveSource = primaryVideoAvailable.map { requested.intersection($0) } ?? requested
                guard effectiveSource.duration > .zero else { continue }

                var insertedSpan = CMTime.zero
                for (role, (assetTrack, available)) in sources {
                    let piece = effectiveSource.intersection(available)
                    guard piece.duration > .zero, let target = track(role) else { continue }
                    let offset = piece.start - effectiveSource.start
                    let at = cursor + offset
                    let end = target.segments.last?.timeMapping.target.end ?? .zero
                    if end < at { target.insertEmptyTimeRange(CMTimeRange(start: end, end: at)) }
                    try target.insertTimeRange(piece, of: assetTrack, at: at)
                    let relativeEnd = offset + piece.duration
                    if relativeEnd > insertedSpan {
                        insertedSpan = relativeEnd
                    }
                }
                guard insertedSpan > .zero else { continue }

                var length = insertedSpan
                if clip.speed != 1 {
                    let scaled = time(insertedSpan.seconds / clip.speed)
                    guard scaled > .zero else { continue }
                    composition.scaleTimeRange(CMTimeRange(start: cursor, duration: length), toDuration: scaled)
                    length = scaled
                }
                let actualSourceStart = effectiveSource.start.seconds
                let actualSourceEnd = (effectiveSource.start + insertedSpan).seconds
                if let prev = lastSegmentMeta,
                   prev.fileName == clip.fileName,
                   abs(prev.sourceEnd - actualSourceStart) < 0.001,
                   abs(prev.speed - clip.speed) < 0.001 {
                    audioSeamlessBoundaries.insert(audioSegmentRanges.count - 1)
                }
                audioSegmentRanges.append(CMTimeRange(start: cursor, duration: length))
                audioSegmentClipIDs.append(clip.id)
                lastSegmentMeta = (clip.fileName, actualSourceEnd, clip.speed)
                cursor = cursor + length
            }
            if cursor > start {
                parts.append(Part(timeRange: CMTimeRange(start: start, end: cursor), layout: clip.layoutOverride,
                                  hasScreen: sources[.screen] != nil, hasCamera: sources[.camera] != nil, clip: clip))
            }
        }
        // The player and the export get an immutable copy; audio levels refer to its tracks.
        let copy = composition.copy() as! AVComposition
        let totalDuration = copy.duration
        var clampedParts: [Part] = parts.compactMap { part in
            let s = min(part.timeRange.start, totalDuration)
            let e = min(part.timeRange.end, totalDuration)
            guard e > s else { return nil }
            var adjusted = part
            adjusted.timeRange = CMTimeRange(start: s, end: e)
            return adjusted
        }
        // The drawing instructions must cover the whole composition, or the export
        // fails with "The video could not be composed" (-11841). A sped-up audio
        // piece can end a fraction of a nanosecond after the video (rounded on a
        // nanosecond timescale), so stretch the last part to the very end.
        if let last = clampedParts.indices.last, clampedParts[last].timeRange.end < totalDuration {
            clampedParts[last].timeRange = CMTimeRange(start: clampedParts[last].timeRange.start, end: totalDuration)
        }
        let preloadedCursorTracks = await cursorTracksTask.value
        return EditedVideo(composition: copy, parts: clampedParts, clips: clips, folder: folder,
                           cursorTracks: preloadedCursorTracks,
                           screenTrackID: tracks[.screen]?.trackID, cameraTrackID: tracks[.camera]?.trackID,
                           systemTrack: tracks[.systemAudio].flatMap { copy.track(withTrackID: $0.trackID) },
                           microphoneTrack: tracks[.microphone].flatMap { copy.track(withTrackID: $0.trackID) },
                           audioSegmentRanges: audioSegmentRanges,
                           audioSeamlessBoundaries: audioSeamlessBoundaries,
                           audioSegmentClipIDs: audioSegmentClipIDs)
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
        let byID = Dictionary(uniqueKeysWithValues: newClips.map { ($0.id, $0) })
        for index in parts.indices {
            if let updated = byID[parts[index].clip.id] {
                parts[index].layout = updated.layoutOverride
                parts[index].clip = updated
            }
        }
    }

    /// Drawing instructions for `style` at `renderSize` (the canvas, or a
    /// smaller size for a lighter preview; everything scales).
    func videoComposition(style: VideoStyle, captions: [CaptionCue] = [],
                          cursorTracks: [String: CursorTrack]? = nil,
                          renderSize: CGSize = EditedVideo.canvas,
                          decodeAllTracks: Bool = false) -> AVVideoComposition {
        let video = AVMutableVideoComposition()
        video.customVideoCompositorClass = Compositor.self
        video.frameDuration = CMTime(value: 1, timescale: Self.frameRate)
        video.renderSize = renderSize
        video.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        video.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        video.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        let activeCaptions = style.captionsEnabled ? captions : []
        let tracks = cursorTracks ?? self.cursorTracks
        let showWatermark = !WatermarkLicense.isUnlockedSnapshot || style.watermarkEnabled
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
                                    autoZoom: zoom,
                                    showWatermark: showWatermark,
                                    texts: part.clip.textPieces().map {
                                        FrameInstruction.PlacedText(text: $0.text,
                                                                    start: part.timeRange.start.seconds + $0.start,
                                                                    end: part.timeRange.start.seconds + $0.end,
                                                                    fadesIn: $0.fadesIn, fadesOut: $0.fadesOut)
                                    },
                                    decodeAllTracks: decodeAllTracks)
        }
        return video
    }

    func audioMix(style: VideoStyle) -> AVAudioMix {
        let mix = AVMutableAudioMix()
        let speedChanged = hasSpeedChanges
        let clipsByID = Dictionary(clips.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // Use Apple's time-domain algorithm for microphone speech (keeps natural
        // vocal tone/formants at 1.25x-2x without metallic coloration) and spectral
        // for system audio/music. A track's level is the project volume (0 when
        // switched off for the project), and 0 in clips muted on their own.
        let tracks: [(AVCompositionTrack?, Double, AVAudioTimePitchAlgorithm, (Clip) -> Bool)] = [
            (systemTrack, style.systemMuted ? 0 : style.systemVolume, .spectral, { $0.systemAudioMuted }),
            (microphoneTrack, style.microphoneMuted ? 0 : style.microphoneVolume, .timeDomain, { $0.microphoneMuted }),
        ]
        mix.inputParameters = tracks.compactMap { track, volume, pitchAlgorithm, isMuted in
            guard let track else { return nil }
            let parameters = AVMutableAudioMixInputParameters(track: track)
            if speedChanged {
                parameters.audioTimePitchAlgorithm = pitchAlgorithm
            }
            let ranges = audioSegmentRanges
            let levels: [Float] = ranges.indices.map { index in
                let muted = index < audioSegmentClipIDs.count
                    && (clipsByID[audioSegmentClipIDs[index]].map(isMuted) ?? false)
                return muted ? 0 : Float(volume)
            }
            parameters.setVolume(levels.first ?? Float(volume), at: .zero)
            guard levels.contains(where: { $0 > 0 }) else { return parameters }
            // Short fades (≤15 ms) at every cut avoid clicks; a mute starts or
            // ends at a clip boundary the same way.
            if let first = ranges.first {
                let dur = first.duration.seconds
                if dur >= 0.009 {
                    let fade = Self.time(min(0.015, dur / 3))
                    parameters.setVolumeRamp(fromStartVolume: 0, toEndVolume: levels[0],
                                             timeRange: CMTimeRange(start: first.start, duration: fade))
                }
            }
            if ranges.count > 1 {
                for index in 0..<(ranges.count - 1) {
                    let level = levels[index]
                    let nextLevel = levels[index + 1]
                    guard !audioSeamlessBoundaries.contains(index) || level != nextLevel else { continue }
                    let current = ranges[index]
                    let next = ranges[index + 1]
                    let currentDur = current.duration.seconds
                    let nextDur = next.duration.seconds
                    if currentDur >= 0.009 {
                        let fadeOut = Self.time(min(0.015, currentDur / 3))
                        parameters.setVolumeRamp(fromStartVolume: level, toEndVolume: 0,
                                                 timeRange: CMTimeRange(start: current.end - fadeOut, duration: fadeOut))
                    }
                    if nextDur >= 0.009 {
                        let fadeIn = Self.time(min(0.015, nextDur / 3))
                        parameters.setVolumeRamp(fromStartVolume: 0, toEndVolume: nextLevel,
                                                 timeRange: CMTimeRange(start: next.start, duration: fadeIn))
                    } else {
                        parameters.setVolume(nextLevel, at: next.start)
                    }
                }
            }
            if let last = ranges.last, let lastLevel = levels.last {
                let dur = last.duration.seconds
                if dur >= 0.009 {
                    let fade = Self.time(min(0.015, dur / 3))
                    parameters.setVolumeRamp(fromStartVolume: lastLevel, toEndVolume: 0,
                                             timeRange: CMTimeRange(start: last.end - fade, duration: fade))
                }
            }
            return parameters
        }
        return mix
    }
}
