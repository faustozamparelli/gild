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

    /// A recorded file. Transcripts belong to files, not editor entries: the
    /// entries of a split file share one.
    struct FileKey: Hashable {
        var projectID: UUID
        var fileName: String
    }

    private(set) var statuses: [FileKey: Status] = [:]
    private(set) var transcripts: [FileKey: ClipTranscript] = [:]
    /// Incremented whenever `transcripts` changes, so UI and captions see in-place edits.
    private(set) var revision: Int = 0
    private(set) var modelState: ModelState = .unknown
    /// True while the recorder is recording: queued work waits, so recording
    /// stays as light as possible.
    @ObservationIgnored private(set) var isHeld = false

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
        var key: FileKey
        var clipURL: URL
        var sidecarURL: URL
        var clipFileName: String { key.fileName }
    }

    private struct WatchSignature: Equatable {
        var projectID: UUID?
        var phase: AppState.Phase
        var completeFiles: Set<FileKey>
    }

    @ObservationIgnored private var queue: [Job] = []
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var unloadTask: Task<Void, Never>?
    @ObservationIgnored private let engine = SpeechEngine()
    /// The model is freed after this long without work (it takes ~1 s to load again).
    @ObservationIgnored var idleUnloadSeconds: TimeInterval = 120
    /// The recorder's project last seen by `watch`.
    @ObservationIgnored private var watchedProjectID: UUID?
    @ObservationIgnored private var lastWatchSignature: WatchSignature?
    @ObservationIgnored private var loadingKeys: Set<FileKey> = []
    @ObservationIgnored private var projectEpoch: [UUID: Int] = [:]

    func status(of clip: Clip, in projectID: UUID) -> Status? { statuses[FileKey(projectID: projectID, fileName: clip.fileName)] }
    func transcript(of clip: Clip, in projectID: UUID) -> ClipTranscript? {
        transcripts[FileKey(projectID: projectID, fileName: clip.fileName)]
    }

    func hasPendingJobs(for projectID: UUID, clipFileNames: Set<String>) -> Bool {
        clipFileNames.contains { fileName in
            let key = FileKey(projectID: projectID, fileName: fileName)
            if loadingKeys.contains(key) { return true }
            let status = statuses[key]
            return status == .queued || status == .transcribing
        }
    }

    /// Replaces the in-memory transcript for a clip file (used by visual self-tests).
    func setTranscript(_ transcript: ClipTranscript, projectID: UUID) {
        let key = FileKey(projectID: projectID, fileName: transcript.clipFileName)
        loadingKeys.remove(key)
        transcripts[key] = transcript
        statuses[key] = .done
        revision += 1
    }

    /// Drops any queued work and cached transcript state for a discarded take.
    func discard(fileName: String, in projectID: UUID) {
        let key = FileKey(projectID: projectID, fileName: fileName)
        queue.removeAll { $0.key == key }
        loadingKeys.remove(key)
        statuses[key] = nil
        if transcripts.removeValue(forKey: key) != nil {
            revision += 1
        }
    }

    /// Updates a single word in memory and rewrites the sidecar file.
    func updateWord(at wordIndex: Int, to newText: String, clipFileName: String, projectID: UUID, projectFolder: URL) {
        let trimmed = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = FileKey(projectID: projectID, fileName: clipFileName)
        guard !trimmed.isEmpty, var transcript = transcripts[key], transcript.words.indices.contains(wordIndex) else { return }
        transcript.words[wordIndex].text = trimmed
        transcript.text = transcript.words.map(\.text).joined(separator: " ")
        transcripts[key] = transcript
        revision += 1
        try? TranscriptFiles.write(transcript, to: TranscriptFiles.url(clipFileName: clipFileName, projectFolder: projectFolder))
    }

    /// Loads the transcripts already on disk for the project's finished files
    /// and queues the files that have none. Cheap to call often: files it
    /// already knows are skipped.
    func load(project: Project, store: ProjectStore = ProjectStore()) {
        let folder = store.folder(for: project.id)
        let epoch = projectEpoch[project.id, default: 0]
        var pendingReads: [(key: FileKey, clipURL: URL, sidecar: URL)] = []

        for clip in project.clips where clip.status == .complete && !clip.isDeleted {
            let key = FileKey(projectID: project.id, fileName: clip.fileName)
            guard statuses[key] == nil, !loadingKeys.contains(key) else { continue }
            let sidecar = TranscriptFiles.url(clipFileName: clip.fileName, projectFolder: folder)
            let clipURL = store.clipURL(clip, in: project)
            if FileManager.default.fileExists(atPath: sidecar.path) {
                loadingKeys.insert(key)
                pendingReads.append((key: key, clipURL: clipURL, sidecar: sidecar))
            } else {
                enqueue(Job(key: key, clipURL: clipURL, sidecarURL: sidecar))
            }
        }

        guard !pendingReads.isEmpty else { return }
        Task.detached(priority: .utility) { [weak self] in
            for item in pendingReads {
                let transcript = TranscriptFiles.read(item.sidecar)
                await self?.applyLoadedTranscript(
                    transcript,
                    key: item.key,
                    clipURL: item.clipURL,
                    sidecar: item.sidecar,
                    epoch: epoch
                )
            }
        }
    }

    private func applyLoadedTranscript(
        _ transcript: ClipTranscript?,
        key: FileKey,
        clipURL: URL,
        sidecar: URL,
        epoch: Int
    ) {
        guard projectEpoch[key.projectID, default: 0] == epoch,
              loadingKeys.remove(key) != nil,
              statuses[key] == nil else { return }
        if let transcript {
            transcripts[key] = transcript
            statuses[key] = .done
            revision += 1
        } else {
            enqueue(Job(key: key, clipURL: clipURL, sidecarURL: sidecar))
        }
    }

    /// Transcribes the clip's file again (replacing its sidecar).
    func retranscribe(_ clip: Clip, in project: Project, store: ProjectStore = ProjectStore()) {
        let folder = store.folder(for: project.id)
        enqueue(Job(key: FileKey(projectID: project.id, fileName: clip.fileName), clipURL: store.clipURL(clip, in: project),
                    sidecarURL: TranscriptFiles.url(clipFileName: clip.fileName, projectFolder: folder)))
    }

    /// Follows the recorder: every clip of its project that finishes gets
    /// queued (and clips left untranscribed by an earlier session too). Work
    /// waits while a clip is recording, and the queue and results of a
    /// project the recorder closes (or deletes after export) are dropped.
    func watch(_ state: AppState) {
        // Tracks only the project and phase, not this service's own state.
        let (project, phase) = withObservationTracking { (state.project, state.phase) } onChange: { [weak self] in
            Task { @MainActor in self?.watch(state) }
        }
        let completeFiles = project.map { project in
            Set(project.clips.lazy.filter { $0.status == .complete && !$0.isDeleted }.map {
                FileKey(projectID: project.id, fileName: $0.fileName)
            })
        } ?? []
        let signature = WatchSignature(projectID: project?.id, phase: phase, completeFiles: completeFiles)
        guard signature != lastWatchSignature else { return }
        lastWatchSignature = signature

        if let old = watchedProjectID, old != project?.id { forget(projectID: old) }
        watchedProjectID = project?.id
        let held = phase == .recording
        if held != isHeld {
            isHeld = held
            if !held { startWorker() }
        }
        if let project { load(project: project, store: state.store) }
    }

    private func forget(projectID: UUID) {
        projectEpoch[projectID, default: 0] += 1
        loadingKeys = loadingKeys.filter { $0.projectID != projectID }
        queue.removeAll { $0.key.projectID == projectID }
        statuses = statuses.filter { $0.key.projectID != projectID }
        let oldCount = transcripts.count
        transcripts = transcripts.filter { $0.key.projectID != projectID }
        if transcripts.count != oldCount {
            revision += 1
        }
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
        loadingKeys.remove(job.key)
        queue.removeAll { $0.key == job.key }
        queue.append(job)
        statuses[job.key] = .queued
        startWorker()
    }

    private func resumeAfterDownload() {
        for (id, status) in statuses where status == .modelMissing { statuses[id] = .queued }
        startWorker()
    }

    private func startWorker() {
        guard worker == nil, !queue.isEmpty, !isHeld else { return }
        if modelState == .unknown || modelState == .installed {
            modelState = SpeechEngine.isModelInstalled ? .installed : .missing
        }
        guard modelState == .installed else {
            for job in queue { statuses[job.key] = .modelMissing }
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
        guard !queue.isEmpty, modelState == .installed, !isHeld else {
            worker = nil
            scheduleUnload()
            return nil
        }
        let job = queue.removeFirst()
        statuses[job.key] = .transcribing
        return job
    }

    private func finish(_ job: Job, _ outcome: Result<(ClipTranscript, Run), Error>) {
        // Its project was closed or deleted meanwhile (`forget` dropped its status).
        guard statuses[job.key] != nil else { return }
        switch outcome {
        case .success(let (transcript, run)):
            transcripts[job.key] = transcript
            statuses[job.key] = .done
            revision += 1
            runs.append(run)
        case .failure(TranscriptError.modelMissing):
            modelState = .missing
            statuses[job.key] = .modelMissing
            queue.insert(job, at: 0)
        case .failure(let error):
            if !FileManager.default.fileExists(atPath: job.clipURL.path) {
                // Discarded while waiting.
                statuses[job.key] = nil
            } else {
                statuses[job.key] = .failed(error.localizedDescription)
            }
        }
        if modelState == .missing { for job in queue { statuses[job.key] = .modelMissing } }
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
            guard FileManager.default.fileExists(atPath: job.clipURL.path) else {
                throw CancellationError()
            }
            try TranscriptFiles.write(transcript, to: job.sidecarURL)
            return .success((transcript, run))
        } catch {
            return .failure(error)
        }
    }
}
