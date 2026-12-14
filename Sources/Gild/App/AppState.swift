import AppKit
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

    private static let selectedMicrophoneDefaultsKey = "ciak.selectedMicrophoneID"

    var phase: Phase = .starting {
        didSet {
            if phase != oldValue { setSilenceTimer(running: phase == .recording) }
            updateAreaFrame()
        }
    }
    private(set) var isCaptureReady = false
    var mode: RecordingMode = .faceAndScreen
    var screenChoices: [ScreenChoice] = []
    var selectedScreenID: String?
    var cameras: [AVCaptureDevice] = []
    var selectedCameraID: String?
    var microphones: [AVCaptureDevice] = []
    var selectedMicrophoneID: String? = UserDefaults.standard.string(forKey: "ciak.selectedMicrophoneID") {
        didSet {
            guard selectedMicrophoneID != oldValue else { return }
            if let id = selectedMicrophoneID {
                UserDefaults.standard.set(id, forKey: Self.selectedMicrophoneDefaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.selectedMicrophoneDefaultsKey)
            }
        }
    }
    var captureOptions: ScreenCaptureOptions = ScreenCaptureOptions.load()
    /// The last area chosen with "Select area"; recorded when the screen
    /// choice is `CaptureArea.choiceID`.
    private(set) var captureArea: CaptureArea? = CaptureArea.load()
    var project: Project? {
        didSet {
            // Remembered so the next launch reopens the project you had open.
            guard project?.id != oldValue?.id, !GlobalShortcuts.isSelfTestRun else { return }
            if let id = project?.id {
                UserDefaults.standard.set(id.uuidString, forKey: Self.lastProjectDefaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.lastProjectDefaultsKey)
            }
        }
    }
    private static let lastProjectDefaultsKey = "gild.lastProjectID"
    /// Wall-clock start of the clip being recorded (for the elapsed timer).
    var clipStartDate: Date?
    /// True while recording if the microphone has been quiet for over 5 s.
    var isMicSilent = false
    /// Latest microphone level. Not observed: the meter reads it through
    /// `onMicLevel`, so level updates never re-render the SwiftUI window.
    @ObservationIgnored private(set) var micLevel = AudioLevel()
    @ObservationIgnored var onMicLevel: ((AudioLevel) -> Void)?
    @ObservationIgnored private var silenceTimer: Timer?
    @ObservationIgnored private var permissionWarning: String?
    var message: String?
    /// Counts 3, 2, 1 down before a clip starts when `countdownEnabled`.
    private(set) var countdown: Int? {
        didSet { updateAreaFrame() }
    }
    var countdownEnabled = UserDefaults.standard.bool(forKey: "gild.countdownEnabled") {
        didSet { UserDefaults.standard.set(countdownEnabled, forKey: "gild.countdownEnabled") }
    }
    @ObservationIgnored private var countdownTask: Task<Void, Never>?

    @ObservationIgnored let engine = CaptureEngine()
    var store = ProjectStore()
    @ObservationIgnored private var content: SCShareableContent?
    @ObservationIgnored private var recordingClipID: UUID?
    @ObservationIgnored private var clipStartHost: Double = 0
    /// Clips whose file is still being finished.
    @ObservationIgnored private(set) var finishingCount = 0
    /// Set by the editor while an export runs (switching or deleting projects is blocked).
    @ObservationIgnored var isExporting = false
    /// Called immediately before `store` is swapped to another projects root.
    @ObservationIgnored var onWillChangeStore: (() -> Void)?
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
        if !screen { permissionWarning = CaptureError.permission("screen recording").localizedDescription }
        else if !camera { permissionWarning = CaptureError.permission("camera").localizedDescription }
        else if !microphone { permissionWarning = CaptureError.permission("microphone").localizedDescription }
        if let permissionWarning { message = permissionWarning }

        let lastOpen = UserDefaults.standard.string(forKey: Self.lastProjectDefaultsKey)
            .flatMap(UUID.init(uuidString:))
            .flatMap { try? store.load(id: $0) }
        if let recent = lastOpen ?? store.mostRecent() {
            project = await store.recover(recent)
        }
        await refreshSources()
        await applySources()
    }

    func refreshSources() async {
        do {
            let content = try await CaptureSources.shareableContent()
            self.content = content
            screenChoices = CaptureSources.screenChoices(in: content, area: captureArea)
            if selectedScreenID == nil || !screenChoices.contains(where: { $0.id == selectedScreenID }) {
                selectedScreenID = screenChoices.first?.id
            }
        } catch {
            if message == nil {
                message = "Cannot list screens: \(error.localizedDescription)"
            }
        }
        cameras = CaptureSources.cameras()
        if selectedCameraID == nil || !cameras.contains(where: { $0.uniqueID == selectedCameraID }) {
            selectedCameraID = cameras.first?.uniqueID
        }
        microphones = CaptureSources.microphones()
        if selectedMicrophoneID == nil || !microphones.contains(where: { $0.uniqueID == selectedMicrophoneID }) {
            selectedMicrophoneID = microphones.first?.uniqueID
        }
    }

    /// A full display or an area of one (the display visibility toggles apply).
    var isCapturingDisplay: Bool {
        selectedScreenID?.hasPrefix("display-") ?? false || isCapturingArea
    }
    var isCapturingArea: Bool { selectedScreenID == CaptureArea.choiceID }

    /// `⌃⌥⌘A` from any app: the user drags a rectangle over a screen (the app
    /// to record stays in front), then that area is recorded at once, after
    /// the countdown if it is on. The area stays the screen choice, so the next
    /// `⌃⌥⌘R` records it again.
    func selectAreaAndRecord() {
        guard phase == .idle || phase == .paused, countdown == nil, !isExporting else { return }
        AreaSelector.shared.begin { [weak self] area in
            // A recording, countdown or export may have started (by hotkey)
            // while the overlay was up: keep the sources it is using.
            guard let self, let area, self.phase == .idle || self.phase == .paused,
                  self.countdown == nil, !self.isExporting else { return }
            self.captureArea = area
            area.save()
            Task {
                if !self.mode.capturesScreen { self.mode = .screen }
                await self.refreshSources()
                self.selectedScreenID = CaptureArea.choiceID
                await self.applySources()
                if self.phase == .paused { self.resume() } else { self.record() }
            }
        }
    }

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
        let wasStarting = phase == .starting
        if let fresh = try? await CaptureSources.shareableContent() {
            self.content = fresh
        }
        guard phase != .recording else { return }
        guard let content, let id = selectedScreenID,
              let filter = CaptureSources.filter(for: id, in: content, options: captureOptions, area: captureArea) else {
            isCaptureReady = false
            appliedSources = []
            if wasStarting { phase = .idle }
            if (self.content != nil && message != permissionWarning) || message == nil {
                message = "No screen to capture."
            }
            return
        }
        let topCrop = CaptureSources.menuBarCrop(for: id, in: content, options: captureOptions)
        var areaRect: CGRect?
        if id == CaptureArea.choiceID {
            areaRect = captureArea.flatMap { area in
                content.displays.first { $0.displayID == area.displayID }.flatMap { area.clamped(to: $0.frame.size) }
            }
            if areaRect == nil {
                isCaptureReady = false
                appliedSources = []
                if wasStarting { phase = .idle }
                message = "The selected area is no longer on a connected display. Select it again."
                return
            }
        }
        let key = [mode.rawValue, selectedScreenID, selectedCameraID, selectedMicrophoneID, captureOptions.sourceKey,
                   String(Int(topCrop)), areaRect.map { "\($0)" }]
        guard key != appliedSources else {
            if wasStarting { phase = .idle }
            return
        }
        let camera = cameras.first { $0.uniqueID == selectedCameraID }
        let microphone = microphones.first { $0.uniqueID == selectedMicrophoneID } ?? CaptureSources.defaultMicrophone()
        do {
            let captureBounds = CaptureSources.captureBounds(for: id, in: content, topCrop: topCrop,
                                                             areaRect: areaRect, areaDisplayID: captureArea?.displayID)
            try await engine.configure(CaptureConfiguration(mode: mode, filter: filter, camera: camera,
                                                            microphone: microphone,
                                                            captureOptions: captureOptions,
                                                            topCrop: topCrop,
                                                            sourceRect: areaRect,
                                                            captureBounds: captureBounds))
            appliedSources = key
            if mode.capturesCamera && camera == nil {
                isCaptureReady = false
                message = "No camera found."
            } else {
                isCaptureReady = true
                if message != permissionWarning { message = nil }
            }
            if wasStarting { phase = .idle }
        } catch {
            isCaptureReady = false
            appliedSources = []
            if wasStarting { phase = .idle }
            message = "Cannot start capture: \(error.localizedDescription)"
        }
    }

    @ObservationIgnored private var exportPauseGeneration: UInt64 = 0

    /// Pauses live capture while exporting so the Media Engine is dedicated to
    /// the export, and restarts sources when export ends.
    func setCapturePausedForExport(_ paused: Bool) async {
        exportPauseGeneration &+= 1
        let gen = exportPauseGeneration
        if paused {
            await configureTask?.value
            guard exportPauseGeneration == gen else { return }
            await engine.pauseForExport()
            appliedSources = []
            isCaptureReady = false
        } else {
            await refreshSources()
            guard exportPauseGeneration == gen else { return }
            await applySources()
        }
    }

    // MARK: Recording

    var canRecord: Bool { phase == .idle && isCaptureReady && countdown == nil && !isExporting }
    var canResume: Bool { phase == .paused && isCaptureReady && countdown == nil && !isExporting }
    var canDiscard: Bool { phase == .recording || project.flatMap(Self.lastRecordedClip(in:)) != nil }

    func record() {
        guard canRecord else { return }
        afterCountdown { [weak self] in
            guard let self, self.canRecord else { return }
            self.beginRecording()
        }
    }

    private func beginRecording() {
        if project == nil {
            do {
                var created = try store.create(name: Self.newProjectName())
                created.style = VideoStyle.lastUsed.forNewProject.forNewProject
                project = created
            } catch {
                message = "Cannot create project: \(error.localizedDescription)"
                return
            }
        }
        startClip()
    }

    func pause() {
        guard phase == .recording else { return }
        finishClip()
        phase = .paused
    }

    func resume() {
        guard canResume else { return }
        afterCountdown { [weak self] in
            guard let self, self.canResume else { return }
            self.startClip()
        }
    }

    /// Runs `start` right away, or after a 3, 2, 1 countdown (a beep and a
    /// big number on the recorded screen each second) when it is turned on.
    private func afterCountdown(_ start: @escaping @MainActor () -> Void) {
        guard countdownEnabled else { return start() }
        let screen = countdownScreen()
        countdownTask = Task { @MainActor [weak self] in
            for n in stride(from: 3, through: 1, by: -1) {
                guard let self, !Task.isCancelled else { return }
                self.countdown = n
                CountdownOverlay.shared.show(n, on: screen)
                NSSound(named: "Tink")?.play()
                try? await Task.sleep(for: .seconds(1))
            }
            guard let self, !Task.isCancelled else { return }
            CountdownOverlay.shared.hide()
            // Let the screen stream deliver a frame without the overlay, so the
            // clip's first (held) frame never shows the "1".
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            self.countdown = nil
            self.countdownTask = nil
            start()
        }
    }

    /// Marks the recorded area on screen while counting down and recording.
    private func updateAreaFrame() {
        let visible = mode.capturesScreen && isCapturingArea && (phase == .recording || countdown != nil)
        guard visible, let area = captureArea,
              let screen = NSScreen.screens.first(where: { $0.displayID == area.displayID }) else {
            AreaFrameOverlay.shared.hide()
            return
        }
        AreaFrameOverlay.shared.show(area.clamped(to: screen.frame.size) ?? area.rect, on: screen)
    }

    /// Stops a running countdown without recording.
    func cancelCountdown() {
        countdownTask?.cancel()
        countdownTask = nil
        countdown = nil
        CountdownOverlay.shared.hide()
    }

    /// The screen being recorded (the one with the area or display, else the
    /// one with the key window), where the countdown is shown.
    private func countdownScreen() -> NSScreen? {
        var displayID: CGDirectDisplayID?
        if mode.capturesScreen, let id = selectedScreenID {
            if id == CaptureArea.choiceID {
                displayID = captureArea?.displayID
            } else if id.hasPrefix("display-") {
                displayID = CGDirectDisplayID(id.dropFirst("display-".count))
            }
        }
        if let displayID, let screen = NSScreen.screens.first(where: { $0.displayID == displayID }) { return screen }
        return NSApp.keyWindow?.screen ?? NSScreen.main
    }

    func stop() {
        cancelCountdown()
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
        } else if let clip = Self.lastRecordedClip(in: project) {
            // A clip still being finished is deleted when its file completes.
            if clip.status == .complete {
                removeClipFiles(fileName: clip.fileName, in: project.id)
            } else {
                TranscriptionService.shared.discard(fileName: clip.fileName, in: project.id)
            }
            project.clips.removeAll { $0.fileName == clip.fileName }
            onTakeDiscarded?(clip.fileName)
        }
        self.project = project
        save()
    }

    /// The most recently recorded live clip, whatever its timeline position
    /// (the editor can reorder clips): highest clip number in the file name
    /// (assigned in recording order), then latest `createdAt`.
    static func lastRecordedClip(in project: Project) -> Clip? {
        func number(_ clip: Clip) -> Int {
            Int(clip.fileName.drop(while: { !$0.isNumber }).prefix(while: { $0.isNumber })) ?? -1
        }
        return project.clips.filter { !$0.isDeleted }.max { a, b in
            (number(a), a.createdAt) < (number(b), b.createdAt)
        }
    }

    /// Videos still being copied in by `importVideos`.
    private(set) var importingCount = 0

    /// Adds videos recorded elsewhere (e.g. dropped on the window) to the end
    /// of the timeline, as screen clips of the open project (a new one if none
    /// is open). Not while recording, counting down or exporting.
    func importVideos(_ urls: [URL]) async {
        guard !urls.isEmpty, phase == .idle || phase == .paused, countdown == nil, !isExporting else { return }
        if project == nil {
            guard createNewProject() != nil else { return }
        }
        for url in urls {
            guard let current = project else { return }
            let projectID = current.id
            let targetStore = store
            var clip = Clip(fileName: String(format: "clip-%04d.mov", current.nextClipNumber), mode: .screen, tracks: [.screen])
            clip.speed = current.style.defaultSpeed
            // Reserve the number first, so a recording or another import
            // started meanwhile never writes the same file name.
            updateProject { $0.nextClipNumber += 1 }
            let destination = targetStore.clipURL(clip, in: current)
            importingCount += 1
            message = "Importing \(url.lastPathComponent)…"
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            do {
                try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                let result = try await ClipImporter.importMovie(from: url, to: destination)
                importingCount -= 1
                guard project?.id == projectID, store.root == targetStore.root else {
                    try? FileManager.default.removeItem(at: destination)
                    message = nil
                    return
                }
                clip.tracks = result.tracks
                clip.duration = result.duration
                clip.status = .complete
                let idle = phase == .idle
                updateProject {
                    $0.clips.append(clip)
                    if idle { $0.status = .recorded }
                }
                message = nil
            } catch {
                importingCount -= 1
                try? FileManager.default.removeItem(at: destination)
                message = "Cannot import \(url.lastPathComponent): \(error.localizedDescription)"
            }
        }
    }

    /// Closes the current project (it stays on disk) so the next recording starts a new one.
    func newProject() {
        guard phase == .idle || phase == .paused else { return }
        if phase == .paused { phase = .idle }
        project = nil
        onProjectSaved?()
    }

    /// Creates and activates a fresh project on disk immediately (used by the
    /// Projects popover and File → New Project menu item).
    @discardableResult
    func createNewProject(name: String? = nil) -> Project? {
        guard phase == .idle || phase == .paused, !isExporting else { return nil }
        if phase == .paused { phase = .idle }
        do {
            var created = try store.create(name: name ?? Self.newProjectName())
            created.style = VideoStyle.lastUsed.forNewProject
            try store.save(created)
            project = created
            onProjectSaved?()
            return created
        } catch {
            message = "Cannot create project: \(error.localizedDescription)"
            return nil
        }
    }

    /// Renames a saved project on disk (and updates `self.project` if active).
    func renameProject(id: UUID, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, phase == .idle || phase == .paused else { return }
        if var active = project, active.id == id {
            active.name = trimmed
            project = active
            save()
            return
        }
        do {
            var loaded = try store.load(id: id)
            loaded.name = trimmed
            try store.save(loaded)
        } catch {
            message = "Cannot rename project: \(error.localizedDescription)"
        }
    }

    /// All projects currently saved on disk, most recently modified first.
    func availableProjects() -> [Project] { store.all() }

    var hasCustomProjectsFolder: Bool { ProjectStore.customRoot != nil }

    /// Lets the user choose a new folder where Gild stores projects.
    func chooseProjectsFolder() {
        guard phase == .idle || phase == .paused, finishingCount == 0, !isExporting else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose Projects Folder"
        panel.prompt = "Use Folder"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = store.root
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if phase == .paused { phase = .idle }
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        onWillChangeStore?()
        ProjectStore.customRoot = url
        store = ProjectStore(root: url)
        let recent = store.mostRecent()
        project = recent
        onProjectSaved?()
        if let recent { recoverProjectIfNeeded(recent) }
    }

    /// Resets project storage back to the default Application Support location.
    func resetProjectsFolder() {
        guard phase == .idle || phase == .paused, finishingCount == 0, !isExporting else { return }
        if phase == .paused { phase = .idle }
        onWillChangeStore?()
        ProjectStore.customRoot = nil
        store = ProjectStore(root: ProjectStore.defaultRoot)
        let recent = store.mostRecent()
        project = recent
        onProjectSaved?()
        if let recent { recoverProjectIfNeeded(recent) }
    }

    /// Opens the current projects folder in Finder.
    func revealProjectsFolder() {
        try? FileManager.default.createDirectory(at: store.root, withIntermediateDirectories: true)
        NSWorkspace.shared.open(store.root)
    }

    /// Switches to another saved project when not recording.
    func switchProject(to id: UUID) {
        guard phase == .idle || phase == .paused, finishingCount == 0, !isExporting, project?.id != id else { return }
        if phase == .paused { phase = .idle }
        do {
            let loaded = try store.load(id: id)
            project = loaded
            onProjectSaved?()
            recoverProjectIfNeeded(loaded)
        } catch {
            message = "Cannot open project: \(error.localizedDescription)"
        }
    }

    private func recoverProjectIfNeeded(_ loaded: Project) {
        guard loaded.clips.contains(where: { $0.status == .recording }) else { return }
        let targetID = loaded.id
        let targetStore = store
        Task { @MainActor [weak self] in
            let recovered = await targetStore.recover(loaded)
            guard let self,
                  self.project?.id == targetID,
                  self.store.root == targetStore.root,
                  self.phase != .recording else { return }
            self.project = recovered
            self.onProjectSaved?()
        }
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
        guard let project, phase == .idle, finishingCount == 0 else { return }
        try store.delete(project)
        self.project = nil
    }

    /// Deletes the exported project `id` (from `exportStore`) after a
    /// successful export. Only that project: if another one is open now, it
    /// stays open.
    func deleteExportedProject(id: UUID, store exportStore: ProjectStore) throws {
        guard phase == .idle, finishingCount == 0 else { return }
        if let project, project.id == id, store.root == exportStore.root {
            try store.delete(project)
            self.project = nil
        } else {
            let folder = exportStore.folder(for: id)
            if FileManager.default.fileExists(atPath: folder.path) {
                try FileManager.default.removeItem(at: folder)
            }
        }
    }

    /// Deletes a saved project by id. If it was open, `openNext` switches to
    /// the most recent remaining project; otherwise none stays open. Throws
    /// while recording, exporting or finishing a clip.
    func deleteProject(id: UUID, openNext: Bool = true) throws {
        guard phase == .idle || phase == .paused, finishingCount == 0, !isExporting else {
            throw CaptureError.writer("stop recording and wait for the export or the last clip to finish first")
        }
        if phase == .paused { phase = .idle }
        var fallback: Project?
        if let current = project, current.id == id {
            try store.delete(current)
            fallback = openNext ? store.mostRecent() : nil
            project = fallback
        } else if let target = try? store.load(id: id) {
            try store.delete(target)
        } else {
            try FileManager.default.removeItem(at: store.folder(for: id))
        }
        onProjectSaved?()
        if let fallback { recoverProjectIfNeeded(fallback) }
    }

    private func startClip() {
        guard var project else { return }
        var clip = Clip(fileName: String(format: "clip-%04d.mov", project.nextClipNumber), mode: mode, tracks: mode.tracks)
        clip.speed = project.style.defaultSpeed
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
        project.status = .recording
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
        let projectID = project.id
        let targetStore = store
        let url = targetStore.clipURL(clip, in: project)
        engine.finishClip(at: CaptureEngine.hostNow) { [weak self] result in
            self?.clipFinished(id: id, projectID: projectID, store: targetStore, url: url, result: result)
        }
    }

    private func clipFinished(id: UUID, projectID: UUID, store targetStore: ProjectStore, url: URL, result: Result<Double, Error>) {
        finishingCount = max(0, finishingCount - 1)
        guard var project, project.id == projectID,
              let index = project.clips.firstIndex(where: { $0.id == id }) else {
            // Discarded while it was being finished: delete its file if that
            // project is still active and no other entry uses it.
            if let project, project.id == projectID, !project.uses(url.lastPathComponent) {
                removeClipFiles(fileName: url.lastPathComponent, in: projectID, store: targetStore)
            }
            return
        }
        switch result {
        case .success(let duration):
            if !duration.isFinite || duration < Clip.minimumPiece {
                let shortClip = project.clips[index]
                removeClipFiles(fileName: shortClip.fileName, in: project.id, store: targetStore)
                project.clips.remove(at: index)
            } else {
                project.clips[index].status = .complete
                project.clips[index].duration = duration
            }
        case .failure(let error):
            let failedClip = project.clips[index]
            removeClipFiles(fileName: failedClip.fileName, in: project.id, store: targetStore)
            project.clips.remove(at: index)
            message = "Clip could not be saved: \(error.localizedDescription)"
        }
        self.project = project
        save()
    }

    private func removeClipFiles(fileName: String, in projectID: UUID, store targetStore: ProjectStore? = nil) {
        let activeStore = targetStore ?? store
        let projectFolder = activeStore.folder(for: projectID)
        try? FileManager.default.removeItem(at: activeStore.clipsFolder(for: projectID).appendingPathComponent(fileName))
        try? FileManager.default.removeItem(at: CursorFiles.url(clipFileName: fileName, projectFolder: projectFolder))
        try? FileManager.default.removeItem(at: TranscriptFiles.url(clipFileName: fileName, projectFolder: projectFolder))
        TranscriptionService.shared.discard(fileName: fileName, in: projectID)
    }

    /// A stopped capture stream (e.g. "Stop sharing", display unplugged)
    /// still has a working writer: finish the clip like a normal stop so the
    /// footage is kept. A failed writer was already cancelled: drop its clip.
    private func handleEngineError(_ text: String) {
        cancelCountdown()
        message = text
        appliedSources = []
        isCaptureReady = false
        if phase == .recording, recordingClipID != nil, engine.isWritingClip {
            finishClip()
            message = text + " The recording so far was saved."
        } else {
            engine.cancelClip()
            if phase == .recording, let id = recordingClipID {
                recordingClipID = nil
                clipStartDate = nil
                project?.clips.removeAll { $0.id == id }
            }
        }
        phase = .idle
        if project?.status == .recording { project?.status = .recorded }
        save()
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
