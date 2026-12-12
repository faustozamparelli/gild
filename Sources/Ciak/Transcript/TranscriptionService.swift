import Foundation
import Observation

/// Transcribes finished clips in the background, one at a time at utility
/// priority, and keeps their transcripts (sidecar files in the project's
/// `transcripts/` folder) for the editor.
@MainActor
@Observable
final class TranscriptionService {
    static let shared = TranscriptionService()

    enum Status: Equatable {
        case queued
        case transcribing
        case done
        case failed(String)
        case modelMissing
    }

    enum ModelState: Equatable {
        case unknown
        case missing
        case downloading
        case downloadFailed(String)
        case installed
    }

    /// Per clip ID.
    private(set) var statuses: [UUID: Status] = [:]
    private(set) var transcripts: [UUID: ClipTranscript] = [:]
    private(set) var modelState: ModelState = .unknown

    /// Last transcription's numbers, for the self-test log.
    struct Run {
        var clipFileName: String
        var audioSeconds: Double
        var readSeconds: Double
        var loadSeconds: Double?
        var transcribeSeconds: Double
    }
    @ObservationIgnored private(set) var runs: [Run] = []

    private struct Job {
        var clipID: UUID
        var clipFileName: String
        var clipURL: URL
        var sidecarURL: URL
    }

    @ObservationIgnored private var queue: [Job] = []
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var unloadTask: Task<Void, Never>?
    @ObservationIgnored private let engine = SpeechEngine()
    /// The model is freed after this long without work (it takes ~1 s to load again).
    @ObservationIgnored var idleUnloadSeconds: TimeInterval = 120

    func status(of clipID: UUID) -> Status? { statuses[clipID] }
    func transcript(of clipID: UUID) -> ClipTranscript? { transcripts[clipID] }

    /// Loads the transcripts already on disk for the project's finished clips
    /// and queues the clips that have none. Cheap to call often: clips it
    /// already knows are skipped.
    func load(project: Project, store: ProjectStore = ProjectStore()) {
        let folder = store.folder(for: project.id)
        for clip in project.clips where clip.status == .complete && !clip.isDeleted && statuses[clip.id] == nil {
            let sidecar = TranscriptFiles.url(clipFileName: clip.fileName, projectFolder: folder)
            if let transcript = TranscriptFiles.read(sidecar) {
                transcripts[clip.id] = transcript
                statuses[clip.id] = .done
            } else {
                enqueue(Job(clipID: clip.id, clipFileName: clip.fileName, clipURL: store.clipURL(clip, in: project), sidecarURL: sidecar))
            }
        }
    }

    /// Transcribes the clip again (replacing its sidecar).
    func retranscribe(_ clip: Clip, in project: Project, store: ProjectStore = ProjectStore()) {
        let folder = store.folder(for: project.id)
        enqueue(Job(clipID: clip.id, clipFileName: clip.fileName, clipURL: store.clipURL(clip, in: project),
                    sidecarURL: TranscriptFiles.url(clipFileName: clip.fileName, projectFolder: folder)))
    }

    /// Follows the recorder: every clip of its project that finishes gets
    /// queued (and clips left untranscribed by an earlier session too).
    func watch(_ state: AppState) {
        // Tracks only the project, not this service's own state.
        let project = withObservationTracking { state.project } onChange: { [weak self] in
            Task { @MainActor in self?.watch(state) }
        }
        if let project { load(project: project, store: state.store) }
    }

    /// Downloads the speech model into FluidAudio's shared folder, then
    /// resumes the queue. Only ever called from the user's button.
    func downloadModel() {
        guard modelState != .downloading else { return }
        modelState = .downloading
        Task.detached(priority: .utility) {
            do {
                try await SpeechEngine.download()
                await MainActor.run {
                    self.modelState = .installed
                    self.resumeAfterDownload()
                }
            } catch {
                await MainActor.run { self.modelState = .downloadFailed(error.localizedDescription) }
            }
        }
    }

    // MARK: Queue

    private func enqueue(_ job: Job) {
        queue.removeAll { $0.clipID == job.clipID }
        queue.append(job)
        statuses[job.clipID] = .queued
        startWorker()
    }

    private func resumeAfterDownload() {
        for (id, status) in statuses where status == .modelMissing { statuses[id] = .queued }
        startWorker()
    }

    private func startWorker() {
        guard worker == nil, !queue.isEmpty else { return }
        if modelState == .unknown || modelState == .installed {
            modelState = SpeechEngine.isModelInstalled ? .installed : .missing
        }
        guard modelState == .installed else {
            for job in queue { statuses[job.clipID] = .modelMissing }
            return
        }
        unloadTask?.cancel()
        let engine = engine
        worker = Task.detached(priority: .utility) { [weak self] in
            while let job = await self?.nextJob() {
                let outcome = await Self.transcribe(job, engine: engine)
                await self?.finish(job, outcome)
            }
        }
    }

    private func nextJob() -> Job? {
        guard !queue.isEmpty, modelState == .installed else {
            worker = nil
            scheduleUnload()
            return nil
        }
        let job = queue.removeFirst()
        statuses[job.clipID] = .transcribing
        return job
    }

    private func finish(_ job: Job, _ outcome: Result<(ClipTranscript, Run), Error>) {
        switch outcome {
        case .success(let (transcript, run)):
            transcripts[job.clipID] = transcript
            statuses[job.clipID] = .done
            runs.append(run)
        case .failure(TranscriptError.modelMissing):
            modelState = .missing
            statuses[job.clipID] = .modelMissing
            queue.insert(job, at: 0)
        case .failure(let error):
            if !FileManager.default.fileExists(atPath: job.clipURL.path) {
                // Discarded while waiting.
                statuses[job.clipID] = nil
            } else {
                statuses[job.clipID] = .failed(error.localizedDescription)
            }
        }
        if modelState == .missing { for job in queue { statuses[job.clipID] = .modelMissing } }
    }

    private func scheduleUnload() {
        unloadTask?.cancel()
        let engine = engine, idle = idleUnloadSeconds
        unloadTask = Task.detached(priority: .background) {
            try? await Task.sleep(for: .seconds(idle))
            guard !Task.isCancelled else { return }
            await engine.unloadIfIdle(after: idle)
        }
    }

    /// Runs off the main actor: reads the clip's audio, transcribes it and
    /// writes the sidecar.
    nonisolated private static func transcribe(_ job: Job, engine: SpeechEngine) async -> Result<(ClipTranscript, Run), Error> {
        do {
            let readStart = Date()
            let audio = try await ClipAudio.read(url: job.clipURL)
            let readSeconds = Date().timeIntervalSince(readStart)
            let step = 0.05
            var transcript = ClipTranscript(clipFileName: job.clipFileName, sourceTrack: audio.role, language: nil, text: "",
                                            duration: audio.duration, words: [], energyStep: step,
                                            energy: audio.energy(step: step), model: SpeechEngine.modelName)
            var run = Run(clipFileName: job.clipFileName, audioSeconds: audio.duration, readSeconds: readSeconds,
                          loadSeconds: nil, transcribeSeconds: 0)
            // The model needs at least a second of audio; shorter clips get an empty transcript.
            if audio.duration >= 1 {
                let (result, timing) = try await engine.transcribe(audio.samples)
                let tokens = (result.tokenTimings ?? []).map {
                    TimedToken(text: $0.token, start: $0.startTime, end: $0.endTime, confidence: Double($0.confidence))
                }
                transcript.words = TranscriptText.words(from: tokens)
                transcript.text = result.text
                transcript.language = TranscriptText.guessLanguage(transcript.words)
                run.loadSeconds = timing.loadSeconds
                run.transcribeSeconds = timing.transcribeSeconds
            }
            try TranscriptFiles.write(transcript, to: job.sidecarURL)
            return .success((transcript, run))
        } catch {
            return .failure(error)
        }
    }
}
