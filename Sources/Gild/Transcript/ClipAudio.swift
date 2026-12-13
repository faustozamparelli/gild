import AVFoundation
import Accelerate

/// A clip's audio track as 16 kHz mono Float32, the speech model's input.
struct ClipAudio {
    static let sampleRate = 16_000.0

    var samples: [Float]
    var role: TrackRole

    var duration: Double { Double(samples.count) / Self.sampleRate }

    /// Reads the first track whose QuickTime name matches one of `roles` (in
    /// order of preference). Clip files name each track by its role; a file
    /// without names falls back to its last audio track, which is the
    /// microphone in Gild's track order. Samples are placed at their time in
    /// the file, so sample 0 is clip time 0 even if the track starts later.
    static func read(url: URL, roles: [TrackRole] = [.microphone, .systemAudio]) async throws -> ClipAudio {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        var named: [TrackRole: AVAssetTrack] = [:]
        for track in tracks {
            let items = try await track.load(.metadata)
            for item in AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .quickTimeUserDataTrackName) {
                if let name = try? await item.load(.stringValue), let role = TrackRole(rawValue: name) { named[role] = track }
            }
        }
        let choice = roles.lazy.compactMap { role in named[role].map { (role, $0) } }.first
        guard let (role, track) = choice ?? tracks.last.map({ (TrackRole.microphone, $0) }) else {
            throw TranscriptError.noAudio
        }

        let duration = (try? await track.load(.timeRange).duration.seconds) ?? 0

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw TranscriptError.noAudio }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? TranscriptError.noAudio }

        var samples: [Float] = []
        samples.reserveCapacity(Int(max(0, duration.isFinite ? duration : 0) * sampleRate) + 16_000)
        while let buffer = output.copyNextSampleBuffer() {
            if samples.isEmpty {
                // Leading offset of the track inside the movie, as silence.
                let start = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
                if start.isFinite, start > 0, start < 10 {
                    samples.append(contentsOf: repeatElement(0, count: Int(start * sampleRate)))
                }
            }
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let count = CMBlockBufferGetDataLength(block) / MemoryLayout<Float>.size
            guard count > 0 else { continue }
            let old = samples.count
            samples.append(contentsOf: repeatElement(0, count: count))
            _ = samples.withUnsafeMutableBufferPointer { pointer in
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * MemoryLayout<Float>.size,
                                           destination: pointer.baseAddress! + old)
            }
        }
        if reader.status == .failed { throw reader.error ?? TranscriptError.noAudio }
        return ClipAudio(samples: samples, role: role)
    }

    /// RMS loudness in dBFS for each `step` seconds of audio (-100 for digital silence).
    func energy(step: Double) -> [Float] {
        let frame = Int(step * Self.sampleRate)
        guard frame > 0 else { return [] }
        return samples.withUnsafeBufferPointer { pointer in
            stride(from: 0, to: pointer.count, by: frame).map { start in
                var rms: Float = 0
                vDSP_rmsqv(pointer.baseAddress! + start, 1, &rms, vDSP_Length(min(frame, pointer.count - start)))
                return rms > 0.00001 ? max(-100, 20 * log10(rms)) : -100
            }
        }
    }
}

enum TranscriptError: LocalizedError {
    case noAudio
    case tooShort
    case modelMissing

    var errorDescription: String? {
        switch self {
        case .noAudio: "The clip has no readable audio track."
        case .tooShort: "The clip is too short to transcribe."
        case .modelMissing: "The speech model is not installed."
        }
    }
}
