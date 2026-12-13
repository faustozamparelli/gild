import AVFoundation
import AppKit
import SwiftUI

/// Hooks transcription into the app and handles its launch arguments:
///
/// - `--transcript-debug`: opens a window with the transcript panel for the
///   recorder's project (the real editor embeds the panel instead).
/// - `--selftest-transcript=<audio file>`: builds a test clip from the audio
///   (as its "microphone" track) in a temporary project, transcribes it, logs
///   the transcript, word times, findings and timings to
///   `~/Library/Application Support/Gild/selftest-transcript.log`, deletes the
///   project and quits. With `--transcript-debug` it shows the panel for the
///   test project instead of quitting. `--selftest-transcript-loop=<seconds>`
///   keeps transcribing the clip again for that long (for load measurements);
///   with `--selftest` running too, the recorder's self-test quits the app.
/// - `--transcript-snapshot=<png>`: with the debug window, saves an image of it.
@MainActor
enum TranscriptHooks {
    static func attach(to state: AppState) {
        TranscriptionService.shared.watch(state)
        let arguments = CommandLine.arguments
        // Single tokens on purpose: a bare extra word in the launch arguments
        // keeps SwiftUI from opening the recorder window (and starting the app).
        if let path = arguments.first(where: { $0.hasPrefix("--selftest-transcript=") }) {
            let loop = arguments.first { $0.hasPrefix("--selftest-transcript-loop=") }
                .flatMap { Double($0.dropFirst("--selftest-transcript-loop=".count)) } ?? 0
            let audio = URL(fileURLWithPath: String(path.dropFirst("--selftest-transcript=".count)))
            let quit = !arguments.contains("--transcript-debug") && !arguments.contains("--selftest")
            Task { await selfTest(audio: audio, loopSeconds: loop, quit: quit) }
        } else if arguments.contains("--transcript-debug") {
            Task {
                // Wait for the recorder to open its project.
                try? await Task.sleep(for: .seconds(2))
                if let project = state.project ?? state.store.mostRecent() { showWindow(project: project, store: state.store) }
            }
        }
    }

    // MARK: Debug window

    private static var window: NSWindow?

    private struct DebugTranscriptPanel: View {
        let project: Project
        let store: ProjectStore

        @ViewState private var minSilence = AnalysisSettings().minSilence
        @ViewState private var unticked: Set<String> = []

        var body: some View {
            TranscriptPanel(
                project: project,
                activeClipID: nil,
                store: store,
                minSilence: $minSilence,
                unticked: $unticked,
                onCut: { id, ranges in
                    let text = ranges.map { String(format: "%.2f–%.2f", $0.lowerBound, $0.upperBound) }
                    print("cut \(id): \(text.joined(separator: ", "))")
                },
                onSeek: { id, seconds in print("seek \(id): \(seconds)") },
                onEditWord: { clip, wordIndex, newText in
                    TranscriptionService.shared.updateWord(
                        at: wordIndex,
                        to: newText,
                        clipFileName: clip.fileName,
                        projectID: project.id,
                        projectFolder: store.folder(for: project.id)
                    )
                }
            )
        }
    }

    static func showWindow(project: Project, store: ProjectStore) {
        let panel = DebugTranscriptPanel(project: project, store: store)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 560),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "Transcript (debug)"
        let host = NSHostingView(rootView: panel.background(Color(nsColor: .windowBackgroundColor)))
        host.sizingOptions = []  // keep the window's size; the transcript wraps to it
        window.contentView = host
        window.setContentSize(NSSize(width: 420, height: 560))
        window.isReleasedWhenClosed = false
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.window = window

        // `--transcript-snapshot=<png>`: saves an image of the panel (for checking its look).
        if let argument = CommandLine.arguments.first(where: { $0.hasPrefix("--transcript-snapshot=") }) {
            let url = URL(fileURLWithPath: String(argument.dropFirst("--transcript-snapshot=".count)))
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                // Drawn offscreen at a typical side-panel size, whatever the window's size.
                let view = NSHostingView(rootView: panel.background(Color(nsColor: .windowBackgroundColor)))
                view.frame = NSRect(x: 0, y: 0, width: 360, height: 520)
                view.layoutSubtreeIfNeeded()
                guard let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
                view.cacheDisplay(in: view.bounds, to: image)
                try? image.representation(using: .png, properties: [:])?.write(to: url)
            }
        }
    }

    // MARK: Self-test

    private static func selfTest(audio: URL, loopSeconds: Double, quit: Bool) async {
        var log: [String] = []
        func note(_ line: String) { log.append(line); print(line) }
        let service = TranscriptionService.shared
        let store = ProjectStore(root: FileManager.default.temporaryDirectory.appendingPathComponent("GildTranscriptTest"))
        var project: Project?

        do {
            note("model folder: \(SpeechEngine.modelFolder.path) installed: \(SpeechEngine.isModelInstalled)")
            var created = try store.create(name: "Transcript self-test")
            var clip = Clip(fileName: "clip-0001.mov", mode: .face, tracks: [.microphone])
            clip.duration = try await TestClip.write(audio: audio, to: store.clipURL(clip, in: created))
            clip.status = .complete
            created.clips = [clip]
            created.status = .recorded
            try store.save(created)
            project = created
            note("test clip: \(String(format: "%.2f", clip.duration)) s")

            let start = Date()
            service.load(project: created, store: store)
            while let status = service.status(of: clip, in: created.id), status == .queued || status == .transcribing {
                try await Task.sleep(for: .milliseconds(50))
            }
            note("status: \(String(describing: service.status(of: clip, in: created.id)!)) after \(String(format: "%.2f", Date().timeIntervalSince(start))) s")

            while Date().timeIntervalSince(start) < loopSeconds {
                service.retranscribe(clip, in: created, store: store)
                while let status = service.status(of: clip, in: created.id), status == .queued || status == .transcribing {
                    try await Task.sleep(for: .milliseconds(50))
                }
            }
            for run in service.runs {
                note(String(format: "run %@: audio %.2f s, read %.3f s, load %@, transcribe %.3f s (%.0f× real time)",
                            run.clipFileName, run.audioSeconds, run.readSeconds,
                            run.loadSeconds.map { String(format: "%.2f s", $0) } ?? "-", run.transcribeSeconds,
                            run.audioSeconds / max(run.transcribeSeconds, 0.001)))
            }
            if let transcript = service.transcript(of: clip, in: created.id) {
                note("language: \(transcript.language ?? "unknown"), source track: \(transcript.sourceTrack.rawValue)")
                note("text: \(transcript.text)")
                for word in transcript.words {
                    note(String(format: "  %6.2f %6.2f  %.2f  %@", word.start, word.end, word.confidence, word.text))
                }
                // Reference for the test: stretches of near digital silence in the audio itself.
                let quiet = TranscriptAnalysis.quietRuns(in: 0...transcript.duration, energy: transcript.energy,
                                                         step: transcript.energyStep, below: -70, maxBlip: 0)
                for run in quiet where run.upperBound - run.lowerBound >= 0.5 {
                    note(String(format: "audio below -70 dBFS: %.2f–%.2f (%.2f s)", run.lowerBound, run.upperBound,
                                run.upperBound - run.lowerBound))
                }
                for finding in TranscriptAnalysis.findings(in: transcript) {
                    note(String(format: "finding %@ %.2f–%.2f (%.2f s), cut %.2f–%.2f", finding.kind.rawValue,
                                finding.start, finding.end, finding.length, finding.cut.lowerBound, finding.cut.upperBound))
                }
            }
        } catch {
            note("error: \(error.localizedDescription)")
        }

        let url = ProjectStore.defaultRoot.deletingLastPathComponent().appendingPathComponent("selftest-transcript.log")
        try? (log.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        if quit {
            if let project { try? store.delete(project) }
            NSApp.terminate(nil)
        } else if CommandLine.arguments.contains("--transcript-debug"), let project {
            showWindow(project: project, store: store)
        }
    }
}

/// Builds a clip-like movie from an audio file: one AAC track named "microphone".
enum TestClip {
    static func write(audio: URL, to url: URL) async throws -> Double {
        let asset = AVURLAsset(url: audio)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw TranscriptError.noAudio }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
            AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1,
        ])
        reader.add(output)

        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 128_000,
        ])
        input.expectsMediaDataInRealTime = false
        let name = AVMutableMetadataItem()
        name.identifier = .quickTimeUserDataTrackName
        name.value = TrackRole.microphone.rawValue as NSString
        input.metadata = [name]
        writer.add(input)

        guard reader.startReading(), writer.startWriting() else { throw writer.error ?? reader.error ?? TranscriptError.noAudio }
        writer.startSession(atSourceTime: .zero)
        while let buffer = output.copyNextSampleBuffer() {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            input.append(buffer)
        }
        input.markAsFinished()
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? TranscriptError.noAudio }
        return try await AVURLAsset(url: url).load(.duration).seconds
    }
}
