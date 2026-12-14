import AVFoundation

/// Copies a video recorded elsewhere into a project as a clip file, laid out
/// like Gild's own clips: the first video track as `.screen`, then the first
/// audio track as `.microphone` (so it is transcribed), each named by its role.
/// Samples are copied as they are (no re-encoding), so it is fast and lossless.
enum ClipImporter {
    struct Result {
        var tracks: [TrackRole]
        var duration: Double
    }

    static func importMovie(from source: URL, to destination: URL) async throws -> Result {
        let asset = AVURLAsset(url: source)
        guard let video = try await asset.loadTracks(withMediaType: .video).first else {
            throw CaptureError.writer("\(source.lastPathComponent) has no video")
        }
        // The editor draws frames as stored: a rotated video (a phone held
        // upright) would come out sideways, so refuse it rather than mislead.
        guard try await video.load(.preferredTransform).isIdentity else {
            throw CaptureError.writer("rotated videos (like phone videos shot upright) can't be imported yet")
        }
        let audio = try await asset.loadTracks(withMediaType: .audio).first
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration >= Clip.minimumPiece else {
            throw CaptureError.writer("\(source.lastPathComponent) is empty")
        }

        let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(outputURL: destination, fileType: .mov)
        var pairs: [(AVAssetReaderTrackOutput, AVAssetWriterInput)] = []
        var roles: [TrackRole] = []
        for (track, role) in [(video, TrackRole.screen), audio.map { ($0, TrackRole.microphone) }].compactMap({ $0 }) {
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { continue }
            let hint = try await track.load(.formatDescriptions).first
            let input = AVAssetWriterInput(mediaType: role.isAudio ? .audio : .video,
                                           outputSettings: nil, sourceFormatHint: hint)
            input.expectsMediaDataInRealTime = false
            let name = AVMutableMetadataItem()
            name.identifier = .quickTimeUserDataTrackName
            name.value = role.rawValue as NSString
            input.metadata = [name]
            guard writer.canAdd(input) else {
                if role == .screen { throw CaptureError.writer("cannot copy the video of \(source.lastPathComponent)") }
                continue  // an audio format a .mov cannot hold: import the video alone
            }
            reader.add(output)
            writer.add(input)
            pairs.append((output, input))
            roles.append(role)
        }

        guard reader.startReading() else {
            throw CaptureError.writer(reader.error?.localizedDescription ?? "cannot read \(source.lastPathComponent)")
        }
        guard writer.startWriting() else {
            reader.cancelReading()
            throw CaptureError.writer(writer.error?.localizedDescription ?? "cannot write the clip")
        }
        // Clip files start at time 0 (the editor reads file time from 0).
        let start = try await video.load(.timeRange).start
        writer.startSession(atSourceTime: start.isNumeric ? start : .zero)

        // One loop feeds every track, taking a sample from whichever input is
        // ready, so a writer waiting to interleave tracks never deadlocks and
        // a failed append stops the whole copy at once.
        let copied = await Task.detached { () -> Bool in
            var open = pairs.map { UncheckedPair(output: $0.0, input: $0.1) }
            while !open.isEmpty {
                var progressed = false
                for (index, pair) in open.enumerated().reversed() where pair.input.isReadyForMoreMediaData {
                    progressed = true
                    guard let sample = pair.output.copyNextSampleBuffer() else {
                        pair.input.markAsFinished()
                        open.remove(at: index)
                        continue
                    }
                    if !pair.input.append(sample) { return false }
                }
                if writer.status == .failed || reader.status == .failed { return false }
                if !progressed { try? await Task.sleep(for: .milliseconds(2)) }
            }
            return true
        }.value

        if !copied || reader.status == .failed || writer.status == .failed {
            reader.cancelReading()
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: destination)
            let error = reader.error ?? writer.error
            throw CaptureError.writer(error?.localizedDescription ?? "cannot copy \(source.lastPathComponent)")
        }
        await writer.finishWriting()
        guard writer.status == .completed else {
            try? FileManager.default.removeItem(at: destination)
            throw CaptureError.writer(writer.error?.localizedDescription ?? "cannot finish the clip")
        }
        let written = try await AVURLAsset(url: destination).load(.duration).seconds
        return Result(tracks: roles, duration: written.isFinite && written > 0 ? written : duration)
    }

    /// Reader output and writer input, used from one task only.
    private struct UncheckedPair: @unchecked Sendable {
        let output: AVAssetReaderTrackOutput
        let input: AVAssetWriterInput
    }
}
