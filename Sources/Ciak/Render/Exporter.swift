import AVFoundation

/// Writes the edited video to an MP4 for YouTube: 1920x1080 at 30 fps,
/// H.264 (or HEVC), AAC audio, index at the front of the file (faststart).
enum Exporter {
    static func export(_ video: EditedVideo, style: VideoStyle, to url: URL, hevc: Bool = false,
                       progress: @escaping @MainActor (Double) -> Void) async throws {
        let preset = hevc ? AVAssetExportPresetHEVC1920x1080 : AVAssetExportPreset1920x1080
        guard let session = AVAssetExportSession(asset: video.composition, presetName: preset) else {
            throw CaptureError.writer("cannot export with preset \(preset)")
        }
        session.videoComposition = video.videoComposition(style: style)
        session.audioMix = video.audioMix(style: style)
        session.audioTimePitchAlgorithm = .spectral
        session.shouldOptimizeForNetworkUse = true
        // Without this the audio comes out ~0.1 s longer than the video (encoder tail).
        session.timeRange = CMTimeRange(start: .zero, duration: video.composition.duration)
        try? FileManager.default.removeItem(at: url)

        let watcher = Task {
            for await state in session.states(updateInterval: 0.2) {
                if case .exporting(let p) = state { await progress(p.fractionCompleted) }
            }
        }
        defer { watcher.cancel() }
        try await session.export(to: url, as: .mp4)
    }
}
