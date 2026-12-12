// Pilot: record the main display (with system audio and microphone) and the
// built-in camera into two files at once, for N seconds.
// Usage: record <output-folder> <seconds>
import AVFoundation
import Foundation
import ScreenCaptureKit

final class Recorder: NSObject, SCRecordingOutputDelegate, AVCaptureFileOutputRecordingDelegate {
    var stream: SCStream?
    let camera = AVCaptureSession()
    let cameraOutput = AVCaptureMovieFileOutput()

    func start(folder: URL) async throws {
        // Screen + system audio + microphone, written by the hardware encoder.
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else { throw NSError(domain: "pilot", code: 1) }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.width = 1920
        config.height = Int(1920.0 * Double(display.height) / Double(display.width))
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.capturesAudio = true
        config.captureMicrophone = true
        config.showsCursor = true
        let stream = SCStream(filter: filter, configuration: config, delegate: nil)
        let recording = SCRecordingOutputConfiguration()
        recording.outputURL = folder.appendingPathComponent("screen.mov")
        recording.outputFileType = .mov
        recording.videoCodecType = .hevc
        try stream.addRecordingOutput(SCRecordingOutput(configuration: recording, delegate: self))
        self.stream = stream

        // Camera, video only, to its own file.
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .unspecified)
        else { throw NSError(domain: "pilot", code: 2) }
        camera.beginConfiguration()
        camera.sessionPreset = .hd1920x1080
        camera.addInput(try AVCaptureDeviceInput(device: device))
        camera.addOutput(cameraOutput)
        camera.commitConfiguration()
        camera.startRunning()

        try await stream.startCapture()
        cameraOutput.startRecording(to: folder.appendingPathComponent("camera.mov"), recordingDelegate: self)
        print("recording: camera=\(device.localizedName)")
    }

    func stop() async throws {
        cameraOutput.stopRecording()
        try await stream?.stopCapture()
        try await Task.sleep(for: .seconds(1))
        camera.stopRunning()
    }

    func recordingOutputDidFinishRecording(_ output: SCRecordingOutput) { print("screen file done") }
    func recordingOutput(_ output: SCRecordingOutput, didFailWithError error: Error) { print("screen failed: \(error)") }
    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo url: URL, from connections: [AVCaptureConnection], error: Error?) {
        print("camera file done \(error.map { "error: \($0)" } ?? "")")
    }
}

let args = CommandLine.arguments
let folder = URL(fileURLWithPath: args[1])
let seconds = Double(args[2]) ?? 10
let recorder = Recorder()
Task {
    do {
        // Ask for every permission up front, so the prompts come together.
        let camera = await AVCaptureDevice.requestAccess(for: .video)
        let microphone = await AVCaptureDevice.requestAccess(for: .audio)
        let screen = CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess()
        print("permissions: camera=\(camera) microphone=\(microphone) screen=\(screen)")
        if args.count > 3, args[3] == "--permissions-only" { exit(0) }
        try await recorder.start(folder: folder)
        try await Task.sleep(for: .seconds(seconds))
        try await recorder.stop()
        exit(0)
    } catch {
        print("error: \(error)")
        exit(1)
    }
}
RunLoop.main.run()
