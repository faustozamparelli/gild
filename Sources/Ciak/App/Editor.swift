import AppKit
import Observation
import UniformTypeIdentifiers

/// The editor half of the window: selection, edits with undo, preview
/// playback, thumbnails and export. The project itself lives in `AppState`
/// (recording appends clips to it); every edit goes through `edit`, which
/// keeps an undo snapshot of the clip list and saves.
@MainActor
@Observable
final class Editor {
    let state: AppState
    let player = PreviewPlayer()
    let thumbnails = Thumbnails()

    var selectedClipID: UUID?
    /// Shows the live camera instead of the edited video while not recording.
    var showsCamera = false
    var exportsHEVC = false
    /// 0...1 while exporting, else nil.
    private(set) var exportProgress: Double?
    private(set) var lastExport: URL?

    /// Clip lists before each edit, newest last.
    @ObservationIgnored private var undoStack: [(clips: [Clip], date: Date)] = []
    private(set) var canUndo = false
    @ObservationIgnored private var keyMonitor: Any?

    init(state: AppState) {
        self.state = state
        state.onProjectSaved = { [weak self] in self?.projectChanged() }
        state.onTakeDiscarded = { [weak self] fileName in
            guard let self else { return }
            // Its file is gone, so no undo may bring it back.
            undoStack = undoStack.map { ($0.clips.filter { $0.fileName != fileName }, $0.date) }
        }
    }

    var project: Project? { state.project }
    var selectedClip: Clip? { project?.clips.first { $0.id == selectedClipID } }
    var isRecording: Bool { state.phase == .recording }
    /// Edits are allowed whenever no clip is being recorded or exported.
    var canEdit: Bool { state.phase != .recording && state.phase != .starting && exportProgress == nil }
    var showsProject: Bool { !isRecording && !showsCamera && !(project?.editedClips.isEmpty ?? true) }

    // MARK: Changes from recording and edits

    /// Keeps thumbnails and the preview in step with the project. While a
    /// clip is recording the preview is paused and no thumbnails are made
    /// (recording stays as light as possible); both catch up once recording
    /// pauses or stops.
    func projectChanged() {
        guard let project = state.project else {
            player.clear()
            thumbnails.removeAll()
            return
        }
        if selectedClipID != nil, selectedClip == nil { selectedClipID = nil }
        if state.phase == .recording {
            player.pause()  // its sound would leak into the microphone
            return
        }
        for clip in project.clips { thumbnails.request(clip, url: state.store.clipURL(clip, in: project)) }
        refreshPreview()
    }

    func refreshPreview() {
        guard let project = state.project, state.phase != .recording else { return }
        player.show(clips: project.editedClips, style: project.style, folder: state.store.clipsFolder(for: project.id))
    }

    /// Applies an edit to the clip list, with undo.
    func edit(_ change: (inout [Clip]) -> Void) {
        guard canEdit, let project = state.project else { return }
        var clips = project.clips
        change(&clips)
        guard clips != project.clips else { return }
        undoStack.append((project.clips, Date()))
        if undoStack.count > 100 { undoStack.removeFirst() }
        canUndo = true
        state.updateProject { $0.clips = clips }
    }

    /// Changes the project's style (not undoable; it is a setting, not an edit).
    func editStyle(_ change: (inout VideoStyle) -> Void) {
        guard let project = state.project else {
            var style = VideoStyle.lastUsed
            change(&style)
            VideoStyle.lastUsed = style
            return
        }
        var style = project.style
        change(&style)
        guard style != project.style else { return }
        VideoStyle.lastUsed = style
        state.updateProject { $0.style = style }
    }

    var style: VideoStyle { state.project?.style ?? VideoStyle.lastUsed }

    func undo() {
        guard canEdit, let last = undoStack.popLast(), let project = state.project else { return }
        // The snapshot's edits, but each file's recording state as it is now:
        // a clip that was still finishing has completed since (or failed and
        // lost its file), so take status and duration from the current
        // entries of that file, and drop entries whose file is gone.
        let current = Dictionary(project.clips.map { ($0.fileName, ($0.status, $0.duration)) }, uniquingKeysWith: { a, _ in a })
        let folder = state.store.clipsFolder(for: project.id)
        let restored: [Clip] = last.clips.compactMap { clip in
            var clip = clip
            if let (status, duration) = current[clip.fileName] {
                clip.status = status
                clip.duration = duration
            } else if clip.status != .complete
                        || !FileManager.default.fileExists(atPath: folder.appendingPathComponent(clip.fileName).path) {
                return nil
            }
            return clip
        }
        // Keep clips recorded after that edit.
        let known = Set(restored.map(\.id))
        let newer = project.clips.filter { !known.contains($0.id) && $0.createdAt > last.date }
        canUndo = !undoStack.isEmpty
        state.updateProject { $0.clips = restored + newer }
    }

    /// The clip under the playhead and the playhead's offset into it.
    func clipAtPlayhead() -> (clip: Clip, offset: Double)? {
        var start = 0.0
        let time = player.time
        let clips = project?.editedClips ?? []
        for clip in clips {
            let end = start + clip.editedDuration
            if time < end || clip.id == clips.last?.id { return (clip, time - start) }
            start = end
        }
        return nil
    }

    /// Edited-video time where `clipID` starts.
    func startTime(of clipID: UUID) -> Double? {
        var start = 0.0
        for clip in project?.editedClips ?? [] {
            if clip.id == clipID { return start }
            start += clip.editedDuration
        }
        return nil
    }

    func deleteSelected() {
        guard let id = selectedClipID else { return }
        edit { $0.removeAll { $0.id == id } }
        selectedClipID = nil
    }

    /// Splits the clip under the playhead into two entries of the same file.
    func splitAtPlayhead() {
        guard let (clip, offset) = clipAtPlayhead() else { return }
        let at = clip.sourceTime(atEditedOffset: offset)
        guard at - clip.trimIn > Clip.minimumPiece, clip.playEnd - at > Clip.minimumPiece else { return }
        var first = clip
        first.trimOut = at
        var second = clip
        second.id = UUID()
        second.trimIn = at
        edit { clips in
            guard let index = clips.firstIndex(where: { $0.id == clip.id }) else { return }
            clips[index] = first
            clips.insert(second, at: index + 1)
        }
        selectedClipID = second.id
    }

    /// Removes the part of the selected clip before (or after) the playhead;
    /// a playhead outside the clip counts as its nearest end. Does nothing if
    /// less than a frame would remain (the clip would vanish) or go.
    func trimAtPlayhead(keepAfter: Bool) {
        guard let clip = selectedClip, let start = startTime(of: clip.id) else { return }
        let at = clip.sourceTime(atEditedOffset: min(max(player.time - start, 0), clip.editedDuration))
        var trimmed = clip
        if keepAfter { trimmed.trimIn = at } else { trimmed.trimOut = at }
        let kept = keepAfter ? clip.playEnd - at : at - clip.trimIn
        let removed = keepAfter ? at - clip.trimIn : clip.playEnd - at
        guard removed >= Clip.minimumPiece, kept > Clip.minimumPiece, trimmed.editedDuration > 0 else { return }
        edit { clips in
            if let index = clips.firstIndex(where: { $0.id == clip.id }) { clips[index] = trimmed }
        }
        if keepAfter { player.seek(to: start) }
    }

    func setSpeed(_ speed: Double, for id: UUID) {
        edit { clips in
            if let index = clips.firstIndex(where: { $0.id == id }) { clips[index].speed = speed }
        }
    }

    func setLayout(_ layout: ClipLayout?, for id: UUID) {
        edit { clips in
            if let index = clips.firstIndex(where: { $0.id == id }) { clips[index].layoutOverride = layout }
        }
    }

    /// Removes stretches of a clip, in seconds of the clip's file (the
    /// transcript panel's `onCut`). Ranges outside the clip's trim are ignored.
    func applyCuts(clipID: UUID, ranges: [ClosedRange<Double>]) {
        guard !ranges.isEmpty else { return }
        edit { clips in
            guard let index = clips.firstIndex(where: { $0.id == clipID }) else { return }
            clips[index].cuts += ranges.map { ClipRange(start: $0.lowerBound, end: $0.upperBound) }
        }
    }

    // MARK: Keyboard

    /// Space plays or pauses, Delete removes the selected clip, S splits at
    /// the playhead, Command-Z undoes. Ignored while typing in a text field.
    func installKeyboardShortcuts() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, NSApp.keyWindow?.firstResponder as? NSText == nil else { return event }
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
            let code = event.keyCode
            return MainActor.assumeIsolated { self.handleKey(code: code, key: key, modifiers: modifiers) } ? nil : event
        }
    }

    private func handleKey(code: UInt16, key: String, modifiers: NSEvent.ModifierFlags) -> Bool {
        if modifiers == .command, key == "z" {
            undo()
            return true
        }
        guard modifiers.isEmpty, canEdit else { return false }
        switch code {
        case 49:  // space
            if showsProject { player.togglePlay() }
            return true
        case 51, 117:  // delete, forward delete
            deleteSelected()
            return true
        default:
            if key == "s" {
                splitAtPlayhead()
                return true
            }
            return false
        }
    }

    // MARK: Export

    var canExport: Bool {
        (state.phase == .idle || state.phase == .paused) && exportProgress == nil && !(project?.editedClips.isEmpty ?? true)
    }

    /// Asks where to save, exports, and on success deletes the project's
    /// clips (only the exported video remains) and starts a fresh project.
    func export() {
        guard canExport, let project else { return }
        player.pause()
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.nameFieldStringValue = "\(project.name).mp4"
        panel.directoryURL = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await export(to: url) }
    }

    /// Returns the export's duration in seconds, or nil if it failed (the
    /// project is then kept).
    @discardableResult
    func export(to url: URL, deleteProject: Bool = true) async -> Double? {
        if state.phase == .paused { state.stop() }
        while state.finishingCount > 0 { try? await Task.sleep(for: .milliseconds(50)) }
        guard let project = state.project else { return nil }
        player.pause()
        exportProgress = 0
        defer { exportProgress = nil }
        let start = Date()
        do {
            let video = try await EditedVideo.build(clips: project.editedClips, folder: state.store.clipsFolder(for: project.id))
            try await Exporter.export(video, style: project.style, to: url, hevc: exportsHEVC) { [weak self] progress in
                self?.exportProgress = progress
            }
        } catch {
            state.message = "Export failed: \(error.localizedDescription) Your clips are kept."
            return nil
        }
        let seconds = Date().timeIntervalSince(start)
        lastExport = url
        state.message = nil
        if deleteProject {
            do {
                try state.deleteProject()
                projectChanged()
                undoStack = []
                canUndo = false
                selectedClipID = nil
                showsCamera = false
            } catch {
                state.message = "Exported, but the recording files could not be deleted: \(error.localizedDescription)"
            }
        }
        return seconds
    }

    /// Lets the user pick a background picture; it is copied next to the
    /// app's projects so later projects can keep using it.
    func chooseBackgroundImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK, let source = panel.url else { return }
        let folder = ProjectStore.defaultRoot.deletingLastPathComponent().appendingPathComponent("Backgrounds", isDirectory: true)
        let target = folder.appendingPathComponent(UUID().uuidString + "-" + source.lastPathComponent)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: source, to: target)
            editStyle { $0.backgroundImagePath = target.path }
        } catch {
            state.message = "Cannot use that picture: \(error.localizedDescription)"
        }
    }
}
