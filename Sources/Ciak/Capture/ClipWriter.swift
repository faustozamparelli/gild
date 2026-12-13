import AVFoundation

struct VideoFormat: Equatable {
    var width: Int
    var height: Int
    var frameRate: Int
    var bitRate: Int
}

/// Writes one clip: a single QuickTime movie with one track per recorded
/// source, in the order of `roles`. Every sample carries a host-clock
/// timestamp; the movie covers exactly [start, end) of host time, so all
/// tracks start and end together.
///
/// Only used from the capture queue.
final class ClipWriter {
    let url: URL
    let roles: [TrackRole]
    let start: CMTime
    private(set) var end: CMTime?

    private let writer: AVAssetWriter
    private var inputs: [TrackRole: AVAssetWriterInput] = [:]
    private var lastVideoTime: [TrackRole: CMTime] = [:]
    private var lastVideoBuffer: [TrackRole: CMSampleBuffer] = [:]
    private var waitingForEnd: Set<TrackRole> = []
    private var finished = false
    private(set) var droppedSamples = 0

    init(url: URL, roles: [TrackRole], start: CMTime, screen: VideoFormat?, camera: VideoFormat?) throws {
        self.url = url
        self.roles = roles
        self.start = start
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        // Fragments make a file interrupted by a crash readable up to the last one.
        writer.movieFragmentInterval = CMTime(value: 2, timescale: 1)

        for role in roles {
            let settings: [String: Any]
            switch role {
            case .screen:
                guard let screen else { throw CaptureError.missingSource("screen") }
                settings = Self.videoSettings(screen)
            case .camera:
                guard let camera else { throw CaptureError.missingSource("camera") }
                settings = Self.videoSettings(camera)
            case .systemAudio:
                settings = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
                            AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 160_000]
            case .microphone:
                settings = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
                            AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 96_000]
            }
            let input = AVAssetWriterInput(mediaType: role.isAudio ? .audio : .video, outputSettings: settings)
            input.expectsMediaDataInRealTime = true
            let name = AVMutableMetadataItem()
            name.identifier = .quickTimeUserDataTrackName
            name.value = role.rawValue as NSString
            input.metadata = [name]
            guard writer.canAdd(input) else { throw CaptureError.writer("cannot add \(role.rawValue) track") }
            writer.add(input)
            inputs[role] = input
        }
        guard writer.startWriting() else { throw CaptureError.writer(writer.error?.localizedDescription ?? "cannot start writing") }
        writer.startSession(atSourceTime: start)
    }

    private static func videoSettings(_ format: VideoFormat) -> [String: Any] {
        [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: format.width,
            AVVideoHeightKey: format.height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: format.bitRate,
                AVVideoExpectedSourceFrameRateKey: format.frameRate,
                AVVideoMaxKeyFrameIntervalKey: format.frameRate * 2,
                // No B-frames: lower encoder latency and work while recording.
                AVVideoAllowFrameReorderingKey: false,
            ] as [String: Any],
        ]
    }

    /// Appends a host-timed sample. Video frames before `start` are dropped;
    /// audio buffers that straddle `start` or `end` are cut at the exact sample.
    func append(_ buffer: CMSampleBuffer, role: TrackRole) {
        guard !finished, let input = inputs[role] else { return }
        let time = buffer.presentationTimeStamp
        if let end, time >= end {
            waitingForEnd.remove(role)
            return
        }
        var sample = buffer
        if role.isAudio {
            guard let trimmed = trimAudio(buffer) else { return }
            sample = trimmed
        } else {
            if time < start { return }
            if let last = lastVideoTime[role], time <= last { return }
        }
        guard input.isReadyForMoreMediaData else {
            droppedSamples += 1
            return
        }
        if input.append(sample), !role.isAudio {
            lastVideoTime[role] = time
            lastVideoBuffer[role] = sample
        }
    }

    /// Starts a video track with an earlier frame shown from `start`, so the
    /// track does not begin with a gap when the source is between frames (or,
    /// for the screen, idle because nothing on screen changed).
    func appendHeldFrame(_ buffer: CMSampleBuffer, role: TrackRole) {
        guard lastVideoTime[role] == nil, let copy = buffer.retimed(to: start) else { return }
        append(copy, role: role)
    }

    private func trimAudio(_ buffer: CMSampleBuffer) -> CMSampleBuffer? {
        let time = buffer.presentationTimeStamp
        let count = buffer.numSamples
        guard count > 0, let rate = buffer.formatDescription?.audioStreamBasicDescription?.mSampleRate, rate > 0
        else { return nil }
        let bufferEnd = time + CMTime(value: CMTimeValue(count), timescale: CMTimeScale(rate))
        if bufferEnd <= start { return nil }
        var first = 0
        var last = count
        if time < start {
            first = max(0, min(count, Int(((start - time).seconds * rate).rounded())))
        }
        if let end, bufferEnd > end {
            last = min(count, max(first, Int(((end - time).seconds * rate).rounded())))
        }
        if first == 0, last == count { return buffer }
        if first >= last { return nil }
        var out: CMSampleBuffer?
        CMSampleBufferCopySampleBufferForRange(allocator: nil, sampleBuffer: buffer,
                                               sampleRange: CFRange(location: first, length: last - first),
                                               sampleBufferOut: &out)
        return out
    }

    /// Ends the clip at `end`. Waits (briefly) until every continuous source
    /// has delivered a sample past `end`, so buffers still in flight when the
    /// user pressed pause are written; the caller calls `finalize` when
    /// `isReadyToFinalize` turns true or after a timeout.
    func requestEnd(at end: CMTime) {
        self.end = max(end, start)
        waitingForEnd = Set(roles.filter { $0 != .screen })
    }

    var isReadyToFinalize: Bool { end != nil && waitingForEnd.isEmpty }

    /// Ends the video tracks at `end` with the last frame they showed, then
    /// finishes the file. `completion` runs on an arbitrary queue.
    func finalize(heldFrames: [TrackRole: CMSampleBuffer], completion: @escaping (Result<Double, Error>) -> Void) {
        guard !finished, let end else { return }
        finished = true
        guard writer.status == .writing else {
            lastVideoBuffer.removeAll()
            completion(.failure(writer.error ?? CaptureError.writer("writing failed")))
            return
        }
        for role in roles where !role.isAudio {
            guard let held = lastVideoBuffer[role] ?? heldFrames[role],
                  let input = inputs[role] else { continue }
            if lastVideoTime[role] == nil {
                if input.isReadyForMoreMediaData, let startCopy = held.retimed(to: start) {
                    if input.append(startCopy) {
                        lastVideoTime[role] = start
                        lastVideoBuffer[role] = startCopy
                    }
                }
            }
            // A static screen sends no frames; repeat the last one at the end
            // time so the track lasts as long as the audio.
            if let last = lastVideoTime[role], last < end - CMTime(value: 1, timescale: 120),
               input.isReadyForMoreMediaData,
               let endCopy = held.retimed(to: end - CMTime(value: 1, timescale: 600)) {
                input.append(endCopy)
            }
        }
        lastVideoBuffer.removeAll()
        guard writer.status == .writing else {
            completion(.failure(writer.error ?? CaptureError.writer("writing failed")))
            return
        }
        writer.endSession(atSourceTime: end)
        for input in inputs.values { input.markAsFinished() }
        let writer = self.writer
        let duration = (end - start).seconds
        writer.finishWriting {
            if writer.status == .completed {
                completion(.success(duration))
            } else {
                completion(.failure(writer.error ?? CaptureError.writer("finishing failed")))
            }
        }
    }

    /// Stops writing and deletes the file.
    func cancel() {
        guard !finished else { return }
        finished = true
        lastVideoBuffer.removeAll()
        writer.cancelWriting()
        try? FileManager.default.removeItem(at: url)
    }

    var failure: Error? { writer.status == .failed ? writer.error : nil }
}

enum CaptureError: LocalizedError {
    case missingSource(String)
    case stream(String)
    case writer(String)
    case permission(String)

    var errorDescription: String? {
        switch self {
        case .missingSource(let name): "No \(name) source is available."
        case .stream(let message): message
        case .writer(let message): "Recording failed: \(message)"
        case .permission(let name): "Gild has no \(name) permission. Allow it in System Settings > Privacy & Security."
        }
    }
}

extension CMSampleBuffer {
    func retimed(to time: CMTime) -> CMSampleBuffer? {
        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var out: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: self, sampleTimingEntryCount: 1,
                                              sampleTimingArray: &timing, sampleBufferOut: &out)
        return out
    }
}
