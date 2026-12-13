import AVFoundation
import Observation
import ScreenCaptureKit

/// The recorder's state: chosen sources, the open project and the
/// recording session (record, pause, resume, discard, stop).
@MainActor
@Observable
final class AppState {
    enum Phase {
        case starting  // asking for permissions, starting sources
        case idle      // sources running, not recording
        case recording
        case paused    // between clips of one recording session
    }

    var phase: Phase = .starting {
        didSet { if phase != oldValue { setSilenceTimer(running: phase == .recording) } }
    }
    var mode: RecordingMode = .faceAndScreen
    var screenChoices: [ScreenChoice] = []
    var selectedScreenID: String?
    var cameras: [AVCaptureDevice] = []
    var selectedCameraID: String?
    var captureOptions: ScreenCaptureOptions = ScreenCaptureOptions.load()
    var project: Project?
    /// Wall-clock start of the clip being recorded (for the elapsed timer).
    var clipStartDate: Date?
    /// True while recording if the microphone has been quiet for over 5 s.
    var isMicSilent = false
    /// Latest microphone level. Not observed: the meter reads it through
    /// `onMicLevel`, so level updates never re-render the SwiftUI window.
    @ObservationIgnored private(set) var micLevel = AudioLevel()
    @ObservationIgnored var onMicLevel: ((AudioLevel) -> Void)?
    @ObservationIgnored private var silenceTimer: Timer?
    var message: String?

    @ObservationIgnored let engine = CaptureEngine()
    @ObservationIgnored let store = ProjectStore()
    @ObservationIgnored private var content: SCShareableContent?
    @ObservationIgnored private var recordingClipID: UUID?
    @ObservationIgnored private var clipStartHost: Double = 0
    /// Clips whose file is still being finished.
    @ObservationIgnored private(set) var finishingCount = 0
    /// Called after every save of the project (clips added, finished, edited).
    @ObservationIgnored var onProjectSaved: (() -> Void)?
    /// Called with the file name of a take deleted by "Discard last".
    @ObservationIgnored var onTakeDiscarded: ((String) -> Void)?

    init() {
        engine.onLevel = { [weak self] level in
            guard let self else { return }
            micLevel = level
            onMicLevel?(level)
            updateMicSilence()
        }
        engine.onError = { [weak self] message in self?.handleEngineError(message) }
    }

    // MARK: Setup

    func start() async {
        TranscriptHooks.attach(to: self)  // transcribes clips as they finish
        let camera = await AVCaptureDevice.requestAccess(for: .video)
        let microphone = await AVCaptureDevice.requestAccess(for: .audio)
        let screen = CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess()
        if !screen { message = CaptureError.permission("screen recording").localizedDescription }
        else if !camera { message = CaptureError.permission("camera").localizedDescription }
        else if !microphone { message = CaptureError.permission("microphone").localizedDescription }

        if let recent = store.mostRecent() {
            project = await store.recover(recent)
        }
        await refreshSources()
        await applySources()
    }

    func refreshSources() async {
        do {
            let content = try await CaptureSources.shareableContent()
            self.content = content
            screenChoices = CaptureSources.screenChoices(in: content)
            if selectedScreenID == nil || !screenChoices.contains(where: { $0.id == selectedScreenID }) {
                selectedScreenID = screenChoices.first?.id
            }
        } catch {
            message = "Cannot list screens: \(error.localizedDescription)"
        }
        cameras = CaptureSources.cameras()
        if selectedCameraID == nil || !cameras.contains(where: { $0.uniqueID == selectedCameraID }) {
            selectedCameraID = cameras.first?.uniqueID
        }
    }

    var isCapturingDisplay: Bool { selectedScreenID?.hasPrefix("display-") ?? false }

    /// Updates screen-capture visibility options, persists them, and reapplies
    /// capture sources when not actively recording.
    func updateCaptureOptions(_ mutate: (inout ScreenCaptureOptions) -> Void) {
        mutate(&captureOptions)
        captureOptions.save()
        if phase != .recording {
            Task { await applySources() }
        }
    }

    /// Restarts the sources after the mode, screen, camera or capture options
    /// changed. Calls run one at a time, and a call that changes nothing does nothing.
    func applySources() async {
        let previous = configureTask
        let task = Task { @MainActor in
            await previous?.value
            await configureSources()
        }
        configureTask = task
        await task.value
    }

    @ObservationIgnored private var configureTask: Task<Void, Never>?
    @ObservationIgnored private var appliedSources: [String?]?

    private func configureSources() async {
        guard phase != .recording else { return }
        let key = [mode.rawValue, selectedScreenID, selectedCameraID, captureOptions.sourceKey]
        guard key != appliedSources else { return }
        guard let content, let id = selectedScreenID,
              let filter = CaptureSources.filter(for: id, in: content, options: captureOptions) else {
            message = "No screen to capture."
            return
        }
        let camera = cameras.first { $0.uniqueID == selectedCameraID }
        if mode.capturesCamera, camera == nil { message = "No camera found." }
        let wasStarting = phase == .starting
        do {
            let topCrop = CaptureSources.menuBarCrop(for: id, in: content, options: captureOptions)
            let captureBounds = CaptureSources.captureBounds(for: id, in: content, topCrop: topCrop)
            try await engine.configure(CaptureConfiguration(mode: mode, filter: filter, camera: camera,
                                                            microphone: CaptureSources.defaultMicrophone(),
                                                            captureOptions: captureOptions,
                                                            topCrop: topCrop,
                                                            captureBounds: captureBounds))
            appliedSources = key
            if wasStarting { phase = .idle }
        } catch {
            message = "Cannot start capture: \(error.localizedDescription)"
        }
    }

    // MARK: Recording

    var canRecord: Bool { phase == .idle }
    var canPause: Bool { phase == .recording }
    var canResume: Bool { phase == .paused }
    var canStop: Bool { phase == .recording || phase == .paused }
    var canDiscard: Bool { phase == .recording || !(project?.completeClips.isEmpty ?? true) }

    func record() {
        guard phase == .idle else { return }
        if project == nil {
            do {
                var created = try store.create(name: Self.newProjectName())
                created.style = VideoStyle.lastUsed
                project = created
            } catch {
                message = "Cannot create project: \(error.localizedDescription)"
                return
            }
        }
        project?.status = .recording
        startClip()
    }

    func pause() {
        guard phase == .recording else { return }
        finishClip()
        phase = .paused
    }

    func resume() {
        guard phase == .paused else { return }
        startClip()
    }

    func stop() {
        guard phase == .recording || phase == .paused else { return }
        if phase == .recording { finishClip() }
        phase = .idle
        project?.status = .recorded
        save()
    }

    /// Discards the clip being recorded (and pauses), or else the most recent
    /// take: every editor entry of the last recorded file (a split take has
    /// several), and the file.
    func discardLast() {
        guard var project else { return }
        if phase == .recording, let id = recordingClipID {
            engine.cancelClip()
            recordingClipID = nil
            clipStartDate = nil
            project.clips.removeAll { $0.id == id }
            phase = .paused
        } else if let clip = project.clips.last(where: { !$0.isDeleted }) {
            // A clip still being finished is deleted when its file completes.
            if clip.status == .complete {
                try? FileManager.default.removeItem(at: store.clipURL(clip, in: project))
                try? FileManager.default.removeItem(at: CursorFiles.url(clipFileName: clip.fileName, projectFolder: store.folder(for: project.id)))
            }
            project.clips.removeAll { $0.fileName == clip.fileName }
            onTakeDiscarded?(clip.fileName)
        }
        self.project = project
        save()
    }

    /// Closes the current project (it stays on disk) so the next recording starts a new one.
    func newProject() {
        guard phase == .idle else { return }
        project = nil
    }

    /// Changes the project (an edit) and saves it.
    func updateProject(_ change: (inout Project) -> Void) {
        guard var project else { return }
        change(&project)
        self.project = project
        save()
    }

    /// Deletes the project folder with all its clips (after a successful
    /// export) and starts over with no project.
    func deleteProject() throws {
        guard let project, phase == .idle else { return }
        try store.delete(project)
        self.project = nil
    }

    private func startClip() {
        guard var project else { return }
        let clip = Clip(fileName: String(format: "clip-%04d.mov", project.nextClipNumber), mode: mode, tracks: mode.tracks)
        let start = CaptureEngine.hostNow
        let cursorURL = clip.tracks.contains(.screen)
            ? CursorFiles.url(clipFileName: clip.fileName, projectFolder: store.folder(for: project.id))
            : nil
        do {
            try engine.startClip(url: store.clipURL(clip, in: project), roles: clip.tracks, start: start, cursorURL: cursorURL)
        } catch {
            message = error.localizedDescription
            return
        }
        project.nextClipNumber += 1
        project.clips.append(clip)
        self.project = project
        recordingClipID = clip.id
        clipStartHost = start.seconds
        clipStartDate = Date()
        phase = .recording
        message = nil
        save()
    }

    private func finishClip() {
        guard let id = recordingClipID, let project, let clip = project.clips.first(where: { $0.id == id }) else { return }
        recordingClipID = nil
        clipStartDate = nil
        finishingCount += 1
        let url = store.clipURL(clip, in: project)
        engine.finishClip(at: CaptureEngine.hostNow) { [weak self] result in
            self?.clipFinished(id: id, url: url, result: result)
        }
    }

    private func clipFinished(id: UUID, url: URL, result: Result<Double, Error>) {
        finishingCount -= 1
        guard var project, let index = project.clips.firstIndex(where: { $0.id == id }) else {
            // Discarded while it was being finished: delete its file (only
            // that one; files of entries deleted in the editor stay for undo).
            // A project closed meanwhile keeps it (recovery finishes it).
            if let project, url.deletingLastPathComponent().path == store.clipsFolder(for: project.id).path,
               !project.uses(url.lastPathComponent) {
                try? FileManager.default.removeItem(at: url)
                try? FileManager.default.removeItem(at: CursorFiles.url(clipFileName: url.lastPathComponent, projectFolder: store.folder(for: project.id)))
            }
            return
        }
        switch result {
        case .success(let duration):
            project.clips[index].status = .complete
            project.clips[index].duration = duration
        case .failure(let error):
            let failedClip = project.clips[index]
            try? FileManager.default.removeItem(at: store.clipURL(failedClip, in: project))
            try? FileManager.default.removeItem(at: CursorFiles.url(clipFileName: failedClip.fileName, projectFolder: store.folder(for: project.id)))
            project.clips.remove(at: index)
            message = "Clip could not be saved: \(error.localizedDescription)"
        }
        self.project = project
        save()
    }

    private func handleEngineError(_ text: String) {
        message = text
        if phase == .recording, let id = recordingClipID {
            recordingClipID = nil
            clipStartDate = nil
            project?.clips.removeAll { $0.id == id }
            phase = .paused
            save()
        }
    }

    private func save() {
        guard let project else { return }
        do { try store.save(project) } catch { message = "Cannot save project: \(error.localizedDescription)" }
        onProjectSaved?()
    }

    // MARK: Display

    /// Also runs once a second while recording, in case the microphone stops
    /// delivering audio altogether.
    private func updateMicSilence() {
        let silent = phase == .recording && CaptureEngine.hostNow.seconds - max(micLevel.lastSoundTime, clipStartHost) > 5
        if silent != isMicSilent { isMicSilent = silent }
    }

    private func setSilenceTimer(running: Bool) {
        silenceTimer?.invalidate()
        silenceTimer = nil
        if running {
            silenceTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateMicSilence() }
            }
        }
        updateMicSilence()
    }

    /// Seconds recorded in the project so far, including the running clip.
    func recordedSeconds(at date: Date) -> Double {
        (project?.recordedDuration ?? 0) + (clipStartDate.map { date.timeIntervalSince($0) } ?? 0)
    }

    private static func newProjectName() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm"
        return "Recording \(formatter.string(from: Date()))"
    }
}
