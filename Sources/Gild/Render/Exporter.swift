import AVFoundation

/// Writes the edited video to an MP4 for YouTube: 1920x1080 or 3840x2160 at 30 fps,
/// H.264 (or HEVC), AAC audio, index at the front of the file (faststart).
enum Exporter {
    static let uhd = CGSize(width: 3840, height: 2160)

    /// Returns a non-fatal notice (e.g. the SRT could not be written), or nil.
    @discardableResult
    static func export(_ video: EditedVideo, project: Project, store: ProjectStore, to url: URL, hevc: Bool = false,
                       exportSRT: Bool = false,
                       progress: @escaping @MainActor (Double) -> Void) async throws -> String? {
        let cues: [CaptionCue]
        if project.style.captionsEnabled || exportSRT {
            let transcripts = CaptionBuilder.loadTranscripts(for: project, store: store)
            cues = CaptionBuilder.build(project: project, transcripts: transcripts)
        } else {
            cues = []
        }
        return try await export(video, style: project.style, captions: cues, to: url, hevc: hevc, exportSRT: exportSRT, progress: progress)
    }

    /// Returns a non-fatal notice (e.g. the SRT could not be written), or nil.
    @discardableResult
    static func export(_ video: EditedVideo, style: VideoStyle, captions: [CaptionCue]? = nil, to url: URL, hevc: Bool = false,
                       size: CGSize = EditedVideo.canvas, exportSRT: Bool = false,
                       progress: @escaping @MainActor (Double) -> Void) async throws -> String? {
        let is4K = size == uhd
        let preset = switch (hevc, is4K) {
        case (true, true): AVAssetExportPresetHEVC3840x2160
        case (true, false): AVAssetExportPresetHEVC1920x1080
        case (false, true): AVAssetExportPreset3840x2160
        case (false, false): AVAssetExportPreset1920x1080
        }
        guard let session = AVAssetExportSession(asset: video.composition, presetName: preset) else {
            throw CaptureError.writer("cannot export with preset \(preset)")
        }
        let burnInCues: [CaptionCue]
        if !style.captionsEnabled {
            burnInCues = []
        } else if let captions {
            burnInCues = captions
        } else {
            let transcripts = CaptionBuilder.loadTranscripts(for: video.clips, projectFolder: video.folder.deletingLastPathComponent())
            burnInCues = CaptionBuilder.build(clips: video.clips, transcripts: transcripts)
        }
        session.videoComposition = video.videoComposition(style: style, captions: burnInCues,
                                                          renderSize: is4K ? uhd : EditedVideo.canvas)
        session.audioMix = video.audioMix(style: style)
        if video.hasSpeedChanges {
            session.audioTimePitchAlgorithm = .timeDomain
        }
        session.shouldOptimizeForNetworkUse = true
        // Without this the audio comes out ~0.1 s longer than the video (encoder tail).
        session.timeRange = CMTimeRange(start: .zero, duration: video.composition.duration)

        let tempURL = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.deletingPathExtension().lastPathComponent).tmp-\(UUID().uuidString).mp4")
        let fileManager = FileManager.default
        try? fileManager.removeItem(at: tempURL)

        let watcher = Task {
            for await state in session.states(updateInterval: 0.2) {
                if case .exporting(let p) = state { await progress(p.fractionCompleted) }
            }
        }
        defer { watcher.cancel() }

        do {
            try Task.checkCancellation()
            try await withTaskCancellationHandler {
                try await session.export(to: tempURL, as: .mp4)
            } onCancel: {
                session.cancelExport()
            }
            try Task.checkCancellation()
            if fileManager.fileExists(atPath: url.path) {
                _ = try fileManager.replaceItemAt(url, withItemAt: tempURL)
            } else {
                try fileManager.moveItem(at: tempURL, to: url)
            }
        } catch {
            try? fileManager.removeItem(at: tempURL)
            throw error
        }

        if exportSRT {
            let srtCues: [CaptionCue]
            if let captions {
                srtCues = captions
            } else if !burnInCues.isEmpty {
                srtCues = burnInCues
            } else {
                let transcripts = CaptionBuilder.loadTranscripts(for: video.clips, projectFolder: video.folder.deletingLastPathComponent())
                srtCues = CaptionBuilder.build(clips: video.clips, transcripts: transcripts)
            }
            let srtURL = url.deletingPathExtension().appendingPathExtension("srt")
            if srtCues.isEmpty {
                // No captions: drop a stale SRT from an earlier export of the same name.
                try? fileManager.removeItem(at: srtURL)
            } else {
                do {
                    try CaptionBuilder.formatSRT(srtCues).write(to: srtURL, atomically: true, encoding: .utf8)
                } catch {
                    return "Exported, but the captions file could not be saved: \(error.localizedDescription)"
                }
            }
        }
        return nil
    }
}
