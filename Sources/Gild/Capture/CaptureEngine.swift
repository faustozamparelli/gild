import AVFoundation
import ScreenCaptureKit

/// What to capture. Built by the app from the user's picks.
struct CaptureConfiguration {
    var mode: RecordingMode
    /// Display or window to capture (system audio comes from the same stream).
    var filter: SCContentFilter
    var camera: AVCaptureDevice?
    var microphone: AVCaptureDevice?
    var captureOptions: ScreenCaptureOptions = ScreenCaptureOptions()
    /// Top points to crop from a display stream (e.g. macOS menu bar + notch strip).
    var topCrop: CGFloat = 0
    /// Part of the display to record (display-local points, top-left origin),
    /// for an area capture. Takes the place of `topCrop`.
    var sourceRect: CGRect? = nil
    /// Global Quartz rect of the captured screen or window, for cursor tracking.
    var captureBounds: CGRect? = nil
}

/// Microphone level of the latest buffers, in dBFS (0 = full scale).
struct AudioLevel: Equatable {
    var peak: Float = -120
    var rms: Float = -120
    /// Host time (seconds) of the last buffer louder than the silence threshold.
    var lastSoundTime: Double = 0
}

/// Runs the capture sources and routes their samples into clip writers.
///
/// Sources run as long as the recorder window is open, so starting a clip is
/// instant; while idle they only keep the latest frame of each source and
/// measure the microphone level (nothing is encoded or written).
///
/// - One ScreenCaptureKit stream gives screen video, system audio and the
///   microphone, all stamped on the host clock.
/// - One AVCaptureSession gives camera video; its timestamps are converted
///   from the session's synchronization clock to the host clock.
/// - Every sample goes through one serial queue, which owns all writer state.
final class CaptureEngine: NSObject, SCStreamOutput, SCStreamDelegate, AVCaptureVideoDataOutputSampleBufferDelegate {
    static let silenceThreshold: Float = -50

    let cameraSession = AVCaptureSession()
    /// Called on the main queue, at most ~15 times a second.
    var onLevel: ((AudioLevel) -> Void)?
    /// Called on the main queue when capture or writing fails.
    var onError: ((String) -> Void)?

    private let queue = DispatchQueue(label: "dev.ciak.capture", qos: .userInteractive)
    private let cameraOutput = AVCaptureVideoDataOutput()
    private var cameraInput: AVCaptureDeviceInput?
    private var stream: SCStream?
    private var configuration: CaptureConfiguration?

    // Capture-queue state.
    private var activeStream: SCStream?
    private var captureBounds: CGRect?
    private var cursorRecorder: CursorRecorder?
    private var screenFormat: VideoFormat?
    private var cameraFormat: VideoFormat?
    private var cameraClock: CMClock?
    private var recent: [TrackRole: [CMSampleBuffer]] = [:]
    private var current: ClipWriter?
    private var finishing: [ClipWriter] = []
    private var level = AudioLevel()
    private var lastLevelReport = 0.0

    static var hostNow: CMTime { CMClockGetTime(CMClockGetHostTimeClock()) }

    // MARK: Sources

    /// (Re)starts the sources for `configuration`. Call only while not recording.
    func configure(_ configuration: CaptureConfiguration) async throws {
        self.configuration = configuration
        queue.sync { captureBounds = configuration.captureBounds }
        try await configureCamera(configuration)
        try await configureStream(configuration)
    }

    /// Stops live screen and camera capture while exporting so the Media Engine
    /// is free for the export. `configure(_:)` restarts them cleanly afterward.
    func pauseForExport() async {
        queue.sync {
            activeStream = nil
            recent.removeAll()
        }
        if let stream {
            self.stream = nil
            try? await stream.stopCapture()
        }
        let session = cameraSession
        if session.isRunning {
            await Task.detached { session.stopRunning() }.value
        }
    }

    func shutdown() async {
        queue.sync {
            activeStream = nil
            cursorRecorder?.cancel()
            cursorRecorder = nil
        }
        if let stream { try? await stream.stopCapture() }
        stream = nil
        let session = cameraSession
        await Task.detached { session.stopRunning() }.value
    }

    private func configureStream(_ configuration: CaptureConfiguration) async throws {
        if let stream {
            queue.sync { activeStream = nil }
            self.stream = nil
            try? await stream.stopCapture()
        }
        let filter = configuration.filter
        let config = SCStreamConfiguration()
        var format: VideoFormat?
        if configuration.mode.capturesScreen {
            let full = filter.contentRect.size
            guard full.width >= 2, full.height >= 2 else {
                throw CaptureError.stream("Selected window is minimized or closed.")
            }
            let crop = min(max(0, configuration.topCrop), max(0, full.height - 100))
            let capturePoints: CGSize
            if let area = configuration.sourceRect {
                config.sourceRect = area
                capturePoints = area.size
            } else if crop > 0 {
                config.sourceRect = CGRect(x: 0, y: crop, width: full.width, height: full.height - crop)
                capturePoints = CGSize(width: full.width, height: full.height - crop)
            } else {
                capturePoints = full
            }
            let size = Self.screenSize(points: capturePoints, scale: CGFloat(filter.pointPixelScale))
            format = VideoFormat(width: size.width, height: size.height, frameRate: 30,
                                 bitRate: size.width * size.height * 3)
            config.width = size.width
            config.height = size.height
            config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
            // Every pixel of a Retina display, never the point-sized version.
            config.captureResolution = .best
        } else {
            // Face mode needs the stream only for audio: keep video tiny and rare.
            config.width = 64
            config.height = 64
            config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        }
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.queueDepth = 6
        config.showsCursor = configuration.captureOptions.showCursor
        config.capturesAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2
        config.excludesCurrentProcessAudio = true
        config.captureMicrophone = true
        config.microphoneCaptureDeviceID = configuration.microphone?.uniqueID

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: queue)
        queue.sync {
            activeStream = stream
            screenFormat = format
            recent[.screen] = nil
        }
        do {
            try await stream.startCapture()
        } catch {
            queue.sync {
                if activeStream === stream { activeStream = nil }
            }
            throw error
        }
        self.stream = stream
    }

    /// The display's own pixels (Retina included), longest side at most
    /// 3840 px (a 5K display is scaled to 4K), native aspect ratio, even
    /// dimensions. Full resolution keeps text sharp in a 4K export and when
    /// auto-zoom enlarges part of the screen.
    static let maximumScreenSide: CGFloat = 3840

    static func screenSize(points: CGSize, scale: CGFloat) -> (width: Int, height: Int) {
        let pixels = CGSize(width: points.width * scale, height: points.height * scale)
        let factor = min(1, maximumScreenSide / max(pixels.width, pixels.height, 1))
        func even(_ value: CGFloat) -> Int { max(2, Int((value * factor / 2).rounded()) * 2) }
        return (even(pixels.width), even(pixels.height))
    }

    private func configureCamera(_ configuration: CaptureConfiguration) async throws {
        let session = cameraSession
        guard configuration.mode.capturesCamera, let device = configuration.camera else {
            if session.isRunning {
                await Task.detached { session.stopRunning() }.value
            }
            queue.sync { cameraFormat = nil; recent[.camera] = nil }
            return
        }
        let needsConfigure = cameraInput?.device != device
            || !session.outputs.contains(cameraOutput)
            || queue.sync { cameraFormat == nil }
        if needsConfigure {
            let format: VideoFormat
            do {
                session.beginConfiguration()
                defer { session.commitConfiguration() }
                if cameraInput?.device != device {
                    if let cameraInput {
                        session.removeInput(cameraInput)
                        self.cameraInput = nil
                    }
                    let input = try AVCaptureDeviceInput(device: device)
                    guard session.canAddInput(input) else { throw CaptureError.missingSource("camera") }
                    session.addInput(input)
                    cameraInput = input
                }
                if !session.outputs.contains(cameraOutput) {
                    cameraOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
                    cameraOutput.alwaysDiscardsLateVideoFrames = true
                    cameraOutput.setSampleBufferDelegate(self, queue: queue)
                    guard session.canAddOutput(cameraOutput) else { throw CaptureError.missingSource("camera output") }
                    session.addOutput(cameraOutput)
                }
                format = try Self.selectCameraFormat(device)
            }
            let clock = session.synchronizationClock
            queue.sync {
                cameraFormat = format
                cameraClock = clock
                recent[.camera] = nil
            }
        }
        if !session.isRunning {
            await Task.detached { session.startRunning() }.value
        }
    }

    /// Picks 1920x1080 if the camera has it (else the widest landscape format
    /// up to 1920 wide) at up to 30 fps.
    private static func selectCameraFormat(_ device: AVCaptureDevice) throws -> VideoFormat {
        func size(_ format: AVCaptureDevice.Format) -> CMVideoDimensions {
            CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        }
        let candidates = device.formats.filter {
            let d = size($0)
            return d.width >= d.height && d.width <= 1920
        }
        guard let best = candidates.first(where: { size($0).width == 1920 && size($0).height == 1080 })
            ?? candidates.max(by: { size($0).width < size($1).width }) ?? device.formats.first
        else { throw CaptureError.missingSource("camera format") }
        let maxRate = best.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 30
        let fps = max(1, Int(min(30, maxRate)))
        try device.lockForConfiguration()
        defer { device.unlockForConfiguration() }
        device.activeFormat = best
        let frameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
        if best.videoSupportedFrameRateRanges.contains(where: { $0.minFrameDuration <= frameDuration && frameDuration <= $0.maxFrameDuration }) {
            device.activeVideoMinFrameDuration = frameDuration
            device.activeVideoMaxFrameDuration = frameDuration
        }
        let d = size(best)
        return VideoFormat(width: Int(d.width), height: Int(d.height), frameRate: fps,
                           bitRate: Int(d.width) * Int(d.height) * 4)
    }

    // MARK: Clips

    /// Starts writing a new clip at host time `start`. Returns once the
    /// writer is ready; samples from `start` on go into the file.
    func startClip(url: URL, roles: [TrackRole], start: CMTime, cursorURL: URL? = nil) throws {
        try queue.sync {
            if let current { current.cancel() }
            cursorRecorder?.cancel()
            cursorRecorder = nil
            let writer = try ClipWriter(url: url, roles: roles, start: start, screen: screenFormat, camera: cameraFormat)
            current = writer
            if roles.contains(.screen), let cursorURL, let bounds = captureBounds {
                let recorder = CursorRecorder(
                    captureBounds: bounds,
                    clipFileName: url.lastPathComponent,
                    startHostTime: start.seconds,
                    sidecarURL: cursorURL
                )
                recorder.start()
                cursorRecorder = recorder
            }
            // Replay what already arrived around `start`: the last frame of
            // each video source (shown from `start`) and recent audio.
            for role in roles {
                let buffers = recent[role] ?? []
                if role.isAudio {
                    buffers.forEach { writer.append($0, role: role) }
                } else {
                    if let held = buffers.last(where: { $0.presentationTimeStamp <= start }) {
                        writer.appendHeldFrame(held, role: role)
                    }
                    buffers.filter { $0.presentationTimeStamp > start }.forEach { writer.append($0, role: role) }
                }
            }
        }
    }

    /// Ends the current clip at host time `end`; `completion` gets its
    /// duration on the main queue once the file is complete.
    func finishClip(at end: CMTime, completion: @escaping (Result<Double, Error>) -> Void) {
        queue.async { [self] in
            let done: (Result<Double, Error>) -> Void = { result in DispatchQueue.main.async { completion(result) } }
            guard let writer = current else {
                cursorRecorder?.cancel()
                cursorRecorder = nil
                done(.failure(CaptureError.writer("no clip is being recorded")))
                return
            }
            current = nil
            cursorRecorder?.finish()
            cursorRecorder = nil
            writer.requestEnd(at: end)
            finishing.append(writer)
            pendingCompletions[ObjectIdentifier(writer)] = done
            // Normally every source passes `end` within a few tens of ms.
            queue.asyncAfter(deadline: .now() + 0.4) { [self] in finalize(writer) }
        }
    }

    private var pendingCompletions: [ObjectIdentifier: (Result<Double, Error>) -> Void] = [:]

    private func finalize(_ writer: ClipWriter) {
        guard let done = pendingCompletions.removeValue(forKey: ObjectIdentifier(writer)) else { return }
        finishing.removeAll { $0 === writer }
        var held: [TrackRole: CMSampleBuffer] = [:]
        for role in writer.roles where !role.isAudio {
            held[role] = recent[role]?.last { $0.presentationTimeStamp < writer.end ?? .positiveInfinity }
        }
        writer.finalize(heldFrames: held, completion: done)
    }

    /// Whether a clip file is being written (false after a writer failure).
    var isWritingClip: Bool { queue.sync { current != nil } }

    /// Drops the clip being written and deletes its file.
    func cancelClip() {
        queue.sync {
            current?.cancel()
            current = nil
            cursorRecorder?.cancel()
            cursorRecorder = nil
        }
    }

    // MARK: Samples

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard buffer.isValid, buffer.dataReadiness == .ready else { return }
        switch type {
        case .screen:
            guard screenFormat != nil, Self.isCompleteFrame(buffer) else { return }
            handle(buffer, role: .screen, keep: 2)
        case .audio:
            handle(buffer, role: .systemAudio, keep: 12)
        case .microphone:
            measureLevel(buffer)
            handle(buffer, role: .microphone, keep: 12)
        @unknown default:
            break
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput buffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard cameraFormat != nil else { return }
        var sample = buffer
        if let clock = cameraClock {
            let host = CMSyncConvertTime(buffer.presentationTimeStamp, from: clock, to: CMClockGetHostTimeClock())
            if host != buffer.presentationTimeStamp, let retimed = buffer.retimed(to: host) { sample = retimed }
        }
        handle(sample, role: .camera, keep: 2)
    }

    private func handle(_ buffer: CMSampleBuffer, role: TrackRole, keep: Int) {
        var list = recent[role] ?? []
        list.append(buffer)
        if list.count > keep { list.removeFirst(list.count - keep) }
        recent[role] = list

        current?.append(buffer, role: role)
        if let current, let error = current.failure {
            self.current = nil
            current.cancel()
            cursorRecorder?.cancel()
            cursorRecorder = nil
            report("Recording failed: \(error.localizedDescription)")
        }
        for writer in finishing {
            writer.append(buffer, role: role)
            if writer.isReadyToFinalize || writer.failure != nil { finalize(writer) }
        }
    }

    private static func isCompleteFrame(_ buffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int else { return false }
        return SCFrameStatus(rawValue: raw) == .complete
    }

    private func measureLevel(_ buffer: CMSampleBuffer) {
        guard let asbd = buffer.formatDescription?.audioStreamBasicDescription,
              asbd.mFormatID == kAudioFormatLinearPCM else { return }
        var peak: Float = 0
        var sum: Float = 0
        var count = 0
        try? buffer.withAudioBufferList { list, _ in
            for audioBuffer in list {
                guard let data = audioBuffer.mData else { continue }
                if asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0, asbd.mBitsPerChannel == 32 {
                    let samples = data.assumingMemoryBound(to: Float.self)
                    let n = Int(audioBuffer.mDataByteSize) / 4
                    for i in 0..<n {
                        let v = abs(samples[i])
                        peak = max(peak, v)
                        sum += v * v
                    }
                    count += n
                } else if asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0, asbd.mBitsPerChannel == 32 {
                    let samples = data.assumingMemoryBound(to: Int32.self)
                    let n = Int(audioBuffer.mDataByteSize) / 4
                    let scale: Float = 2_147_483_648.0
                    for i in 0..<n {
                        let v = abs(Float(samples[i]) / scale)
                        peak = max(peak, v)
                        sum += v * v
                    }
                    count += n
                } else if asbd.mBitsPerChannel == 16 {
                    let samples = data.assumingMemoryBound(to: Int16.self)
                    let n = Int(audioBuffer.mDataByteSize) / 2
                    for i in 0..<n {
                        let v = abs(Float(samples[i]) / 32768)
                        peak = max(peak, v)
                        sum += v * v
                    }
                    count += n
                }
            }
        }
        guard count > 0 else { return }
        func db(_ v: Float) -> Float { v > 0 ? max(-120, 20 * log10(v)) : -120 }
        let now = buffer.presentationTimeStamp.seconds
        level.peak = max(db(peak), level.peak)
        level.rms = max(db((sum / Float(count)).squareRoot()), level.rms)
        if db(peak) > Self.silenceThreshold { level.lastSoundTime = now }
        if now - lastLevelReport >= 1.0 / 15 {
            lastLevelReport = now
            let report = level
            level.peak = -120
            level.rms = -120
            DispatchQueue.main.async { [weak self] in self?.onLevel?(report) }
        }
    }

    // MARK: Errors

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async { [weak self] in
            guard let self, self.activeStream === stream else { return }
            self.activeStream = nil
            // The clip being written (if any) is kept: the app finishes it
            // with `finishClip` like a normal stop, so the footage survives.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if self.stream === stream { self.stream = nil }
                self.onError?("Screen capture stopped: \(error.localizedDescription)")
            }
        }
    }

    private func report(_ message: String) {
        DispatchQueue.main.async { [weak self] in self?.onError?(message) }
    }
}
