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

    var selectedClipIDs: Set<UUID> = []
    /// Key and time of the last edit, so a run of edits to one text (typing,
    /// a drag, a slider) is one undo step.
    @ObservationIgnored private var lastEditKey: String?
    @ObservationIgnored private var lastEditTime = Date.distantPast
    var selectionAnchorID: UUID?
    var selectedClipID: UUID? {
        get {
            if let anchor = selectionAnchorID, selectedClipIDs.contains(anchor) { return anchor }
            return selectedClips.first?.id
        }
        set {
            selectedClipIDs = newValue.map { [$0] } ?? []
            selectionAnchorID = newValue
        }
    }
    /// Shows the live camera instead of the edited video while not recording.
    var showsCamera = false
    /// Whether the transcript panel is visible in the editor.
    var showsTranscript: Bool = UserDefaults.standard.object(forKey: "ciak.showsTranscript") as? Bool ?? true
    /// Observed mirror of `VideoStyle.lastUsed` so style toggles update live before a project exists.
    private var defaultStyle: VideoStyle = VideoStyle.lastUsed
    var exportsHEVC = false
    /// Export at 3840x2160 instead of 1920x1080 (sharper text; YouTube also
    /// streams 4K uploads at a higher quality, even to 1080p viewers).
    var exports4K: Bool = UserDefaults.standard.object(forKey: "gild.exports4K") as? Bool ?? true {
        didSet { UserDefaults.standard.set(exports4K, forKey: "gild.exports4K") }
    }
    /// Shows the projects screen in place of the editor.
    var showsProjects = false
    /// Write a sibling `.srt` subtitle file alongside the exported MP4.
    var exportSRT: Bool = UserDefaults.standard.object(forKey: "ciak.exportSRT") as? Bool ?? false {
        didSet {
            guard exportSRT != oldValue else { return }
            UserDefaults.standard.set(exportSRT, forKey: "ciak.exportSRT")
        }
    }
    /// Minimum pause length (seconds) highlighted in the transcript panel.
    var minSilence: Double = (UserDefaults.standard.object(forKey: "ciak.minSilence") as? Double) ?? 0.7 {
        didSet {
            guard minSilence != oldValue else { return }
            UserDefaults.standard.set(minSilence, forKey: "ciak.minSilence")
        }
    }
    /// Transcript findings the user unticked ("<clip id>/<finding id>"), preserved across panel toggles.
    var untickedFindings: Set<String> = []
    /// 0...1 while exporting, else nil.
    private(set) var exportProgress: Double?
    /// Shown in the post-export banner until dismissed or replaced by a new recording/export.
    var exportBanner: URL?

    private struct CaptionCacheSignature: Equatable {
        var projectID: UUID
        var editedClips: [Clip]
        var transcriptRevision: Int
        var captionsEnabled: Bool
    }

    /// Clip lists before each edit, newest last.
    @ObservationIgnored private var undoStack: [(clips: [Clip], date: Date)] = []
    @ObservationIgnored private var redoStack: [(clips: [Clip], date: Date)] = []
    private(set) var canUndo = false
    private(set) var canRedo = false
    @ObservationIgnored private var loadedProjectID: UUID?
    @ObservationIgnored private var cachedCaptionKey: CaptionCacheSignature?
    @ObservationIgnored private var cachedCaptions: [CaptionCue] = []
    @ObservationIgnored private var pendingStyleSaveTask: Task<Void, Never>?
    @ObservationIgnored private var styleSaveDirty = false
    @ObservationIgnored private var pendingStyleProjectID: UUID?
    @ObservationIgnored private var pendingStyleValue: VideoStyle?
    @ObservationIgnored private nonisolated(unsafe) var keyMonitor: Any?
    @ObservationIgnored private var exportTask: Task<Void, Never>?
    /// Identifies the latest export task, so a cancelled one that ends late
    /// does not clear a newer task.
    @ObservationIgnored private var exportTaskID: UUID?
    /// Bumped by every export run; only the latest run clears the progress.
    @ObservationIgnored private var exportGeneration = 0

    init(state: AppState) {
        self.state = state
        state.onWillChangeStore = { [weak self] in self?.flushPendingSave() }
        state.onProjectSaved = { [weak self] in self?.projectChanged() }
        state.onTakeDiscarded = { [weak self] fileName in
            guard let self else { return }
            // Its file is gone, so neither undo nor redo may bring it back.
            self.lastEditKey = nil
            let currentClips = (self.state.project?.clips ?? []).filter { $0.fileName != fileName }
            self.undoStack = self.pruneStack(self.undoStack, removing: fileName, currentClips: currentClips)
            self.redoStack = self.pruneStack(self.redoStack, removing: fileName, currentClips: currentClips)
            self.canUndo = !self.undoStack.isEmpty
            self.canRedo = !self.redoStack.isEmpty
            self.thumbnails.remove(fileName: fileName)
        }
    }

    deinit {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
    }

    var project: Project? { state.project }
    var selectedClips: [Clip] {
        (state.project?.editedClips ?? []).filter { selectedClipIDs.contains($0.id) }
    }
    var isRecording: Bool { state.phase == .recording }
    /// Edits are allowed whenever no clip is being recorded or exported.
    var canEdit: Bool { state.phase != .recording && state.phase != .starting && exportProgress == nil }
    var showsProject: Bool {
        let liveCamera = showsCamera && state.mode.capturesCamera
        return !isRecording && !liveCamera && !(project?.editedClips.isEmpty ?? true)
    }
    var canTrimAtPlayhead: Bool { canEdit && showsProject && clipAtPlayhead() != nil }
    var hasPendingTranscriptsForCaptions: Bool {
        guard style.captionsEnabled, let project else { return false }
        return TranscriptionService.shared.hasPendingJobs(
            for: project.id,
            clipFileNames: Set(project.editedClips.map(\.fileName))
        )
    }

    func toggleTranscript() {
        showsTranscript.toggle()
        UserDefaults.standard.set(showsTranscript, forKey: "ciak.showsTranscript")
    }

    func selectClip(_ id: UUID, shift: Bool = false, command: Bool = false) {
        let clips = state.project?.editedClips ?? []
        guard let clickedIndex = clips.firstIndex(where: { $0.id == id }) else { return }
        if shift {
            let anchorIndex = selectionAnchorID.flatMap { aid in clips.firstIndex { $0.id == aid } }
                ?? selectedClips.first.flatMap { first in clips.firstIndex { $0.id == first.id } }
            if let anchorIndex {
                let range = min(anchorIndex, clickedIndex)...max(anchorIndex, clickedIndex)
                selectedClipIDs = Set(clips[range].map(\.id))
                if selectionAnchorID == nil || !clips.contains(where: { $0.id == selectionAnchorID }) {
                    selectionAnchorID = clips[anchorIndex].id
                }
            } else {
                selectedClipIDs = [id]
                selectionAnchorID = id
            }
        } else if command {
            if selectedClipIDs.contains(id) {
                selectedClipIDs.remove(id)
                if selectionAnchorID == id {
                    selectionAnchorID = selectedClips.first?.id
                }
            } else {
                selectedClipIDs.insert(id)
                selectionAnchorID = id
            }
        } else {
            selectedClipIDs = [id]
            selectionAnchorID = id
        }
    }

    func clearSelection() {
        selectedClipIDs.removeAll()
        selectionAnchorID = nil
        selectedTextID = nil
    }

    // MARK: Texts

    /// The text being edited in the inspector (and moved by dragging the preview).
    var selectedTextID: UUID? {
        didSet { if selectedTextID != oldValue { lastEditKey = nil } }
    }

    /// A project text with where it starts in the edited video.
    struct PlacedClipText: Identifiable {
        var text: ClipText
        var clipID: UUID
        var start: Double
        var end: Double
        var id: UUID { text.id }
    }

    /// Every text that shows in the edited video, in time order (a text
    /// split across clip halves is listed once, at its first appearance).
    var placedTexts: [PlacedClipText] {
        var result: [PlacedClipText] = []
        var seen = Set<UUID>()
        var clipStart = 0.0
        for clip in project?.editedClips ?? [] {
            for piece in clip.textPieces() where seen.insert(piece.text.id).inserted {
                result.append(PlacedClipText(text: piece.text, clipID: clip.id,
                                             start: clipStart + piece.start, end: clipStart + piece.end))
            }
            clipStart += clip.editedDuration
        }
        return result.sorted { $0.start < $1.start }
    }

    var selectedText: ClipText? {
        guard let id = selectedTextID else { return nil }
        return project?.clips.lazy.flatMap(\.texts).first { $0.id == id }
    }

    /// Adds a 3-second text at the playhead, on the clip under it, and selects it.
    func addText() {
        guard canEdit, let (clip, offset) = clipAtPlayhead(), clip.editedDuration > 0.1 else { return }
        let length = min(3, clip.editedDuration)
        let startOffset = min(max(0, offset), clip.editedDuration - length)
        let start = clip.sourceTime(atEditedOffset: startOffset)
        let end = clip.sourceTime(atEditedOffset: startOffset + length)
        var text = ClipText(text: "Text", start: start, end: end)
        if let current = selectedText {  // the next text looks like the last one
            text.size = current.size
            text.look = current.look
        }
        edit { clips in
            if let index = clips.firstIndex(where: { $0.id == clip.id }) { clips[index].texts.append(text) }
        }
        selectedTextID = text.id
        player.seek(to: (player.time - offset) + startOffset + 0.01)
    }

    /// Changes a text everywhere it is stored (a split clip keeps a copy in
    /// each half). With `continuous` (typing, a drag, a slider), a run of
    /// changes is one undo step.
    func updateText(_ id: UUID, continuous: Bool = false, _ change: (inout ClipText) -> Void) {
        edit(coalescing: continuous ? "text-\(id)" : nil) { clips in
            for c in clips.indices {
                for t in clips[c].texts.indices where clips[c].texts[t].id == id {
                    change(&clips[c].texts[t])
                    clips[c].texts[t].end = max(clips[c].texts[t].end, clips[c].texts[t].start + 0.1)
                }
            }
        }
    }

    func deleteText(_ id: UUID) {
        edit { clips in
            for c in clips.indices { clips[c].texts.removeAll { $0.id == id } }
        }
        if selectedTextID == id { selectedTextID = nil }
    }

    /// Moves a text so it starts at the playhead, keeping its length. The
    /// playhead must be on the clip that holds the text.
    func moveTextToPlayhead(_ id: UUID) {
        guard let (clip, offset) = clipAtPlayhead(), let text = clip.texts.first(where: { $0.id == id }) else {
            state.message = "Move the playhead onto the clip with this text first."
            return
        }
        let start = clip.sourceTime(atEditedOffset: offset)
        updateText(id) {
            $0.end = start + (text.end - text.start)
            $0.start = start
        }
    }

    /// Whether the text shows in the frame at `time` (edited seconds).
    func textShows(_ id: UUID, at time: Double) -> Bool {
        var clipStart = 0.0
        for clip in project?.editedClips ?? [] {
            if clip.textPieces().contains(where: { $0.text.id == id && time >= clipStart + $0.start && time < clipStart + $0.end }) {
                return true
            }
            clipStart += clip.editedDuration
        }
        return false
    }

    /// Selects a text and shows its first frame.
    func selectText(_ id: UUID) {
        selectedTextID = id
        if let placed = placedTexts.first(where: { $0.id == id }) { player.seek(to: placed.start + 0.01) }
    }

    func selectAllClips() {
        let clips = state.project?.editedClips ?? []
        selectedClipIDs = Set(clips.map(\.id))
        if let anchor = selectionAnchorID, !selectedClipIDs.contains(anchor) {
            selectionAnchorID = nil
        }
        if selectionAnchorID == nil {
            selectionAnchorID = clips.first?.id
        }
    }

    // MARK: Changes from recording and edits

    /// Keeps thumbnails and the preview in step with the project. While a
    /// clip is recording the preview is paused and no thumbnails are made
    /// (recording stays as light as possible); both catch up once recording
    /// pauses or stops.
    func projectChanged() {
        handleProjectChangeIfNeeded()
        guard let project = state.project else {
            clearSelection()
            player.clear()
            thumbnails.removeAll()
            return
        }
        let validIDs = Set(project.editedClips.map(\.id))
        selectedClipIDs = selectedClipIDs.intersection(validIDs)
        if let anchor = selectionAnchorID, !validIDs.contains(anchor) {
            selectionAnchorID = selectedClips.first?.id
        }
        if state.phase == .recording {
            exportBanner = nil
            player.pause()  // its sound would leak into the microphone
            return
        }
        for clip in project.completeClips {
            thumbnails.request(clip, url: state.store.clipURL(clip, in: project))
        }
        refreshPreview()
    }

    private func handleProjectChangeIfNeeded() {
        let currentID = state.project?.id
        guard currentID != loadedProjectID else { return }
        if styleSaveDirty, let pendingID = pendingStyleProjectID, pendingID == loadedProjectID {
            let styleToSave = pendingStyleValue ?? defaultStyle
            pendingStyleSaveTask?.cancel()
            pendingStyleSaveTask = nil
            styleSaveDirty = false
            pendingStyleProjectID = nil
            pendingStyleValue = nil
            VideoStyle.lastUsed = styleToSave
            if var previous = try? state.store.load(id: pendingID) {
                previous.style = styleToSave
                try? state.store.save(previous)
            }
        }
        loadedProjectID = currentID
        undoStack = []
        redoStack = []
        canUndo = false
        canRedo = false
        untickedFindings.removeAll()
        cachedCaptionKey = nil
        cachedCaptions = []
        exportBanner = nil
        clearSelection()
        thumbnails.removeAll()
    }

    func refreshPreview() {
        guard let project = state.project, state.phase != .recording else { return }
        let cues: [CaptionCue]
        if project.style.captionsEnabled {
            cues = resolveCaptions(for: project)
        } else {
            cues = []
        }
        player.show(project: project, store: state.store, captions: cues)
    }

    private func resolveCaptions(for project: Project, includeWhenDisabled: Bool = false) -> [CaptionCue] {
        guard project.style.captionsEnabled || includeWhenDisabled else { return [] }
        let editedClips = project.editedClips
        let key = CaptionCacheSignature(
            projectID: project.id,
            // Texts don't change captions: editing them must not rebuild these.
            editedClips: editedClips.map { var clip = $0; clip.texts = []; return clip },
            transcriptRevision: TranscriptionService.shared.revision,
            captionsEnabled: true
        )
        if cachedCaptionKey == key {
            return cachedCaptions
        }
        var transcripts: [String: ClipTranscript] = [:]
        for clip in editedClips where transcripts[clip.fileName] == nil {
            if let inMemory = TranscriptionService.shared.transcript(of: clip, in: project.id) {
                transcripts[clip.fileName] = inMemory
            }
        }
        let missing = editedClips.filter { transcripts[$0.fileName] == nil }
        if !missing.isEmpty {
            let disk = CaptionBuilder.loadTranscripts(for: missing, projectFolder: state.store.folder(for: project.id))
            for (fileName, transcript) in disk where transcripts[fileName] == nil {
                transcripts[fileName] = transcript
            }
        }
        let cues = CaptionBuilder.build(project: project, transcripts: transcripts)
        cachedCaptionKey = key
        cachedCaptions = cues
        return cues
    }

    func refreshCaptionsIfNeeded() {
        guard state.project?.style.captionsEnabled == true else { return }
        refreshPreview()
    }

    /// Applies an edit to the clip list, with undo. Edits with the same
    /// `coalescing` key in a row (typing in one text) share one undo step.
    func edit(coalescing key: String? = nil, _ change: (inout [Clip]) -> Void) {
        guard canEdit, let project = state.project else { return }
        var clips = project.clips
        change(&clips)
        guard clips != project.clips else { return }
        // Merges only edits of the same run: same key, under 1.5 s apart.
        let merges = key != nil && key == lastEditKey && !undoStack.isEmpty
            && Date().timeIntervalSince(lastEditTime) < 1.5
        lastEditKey = key
        lastEditTime = Date()
        if merges {
            redoStack = []
            canRedo = false
            state.updateProject { $0.clips = clips }
            return
        }
        undoStack.append((project.clips, Date()))
        if undoStack.count > 100 { undoStack.removeFirst() }
        redoStack = []
        canUndo = true
        canRedo = false
        state.updateProject { $0.clips = clips }
    }

    /// Changes the project's style (not undoable; it is a setting, not an edit).
    /// Updates in-memory state and preview immediately, debouncing disk and UserDefaults writes.
    func editStyle(_ change: (inout VideoStyle) -> Void) {
        guard exportProgress == nil else { return }
        guard let project = state.project else {
            var style = defaultStyle
            change(&style)
            guard style != defaultStyle else { return }
            defaultStyle = style
            VideoStyle.lastUsed = style
            return
        }
        var style = project.style
        change(&style)
        guard style != project.style else { return }
        defaultStyle = style
        state.project?.style = style
        pendingStyleProjectID = project.id
        pendingStyleValue = style
        styleSaveDirty = true
        refreshPreview()
        scheduleDebouncedStyleSave()
    }

    private func scheduleDebouncedStyleSave() {
        pendingStyleSaveTask?.cancel()
        pendingStyleSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self else { return }
            self.flushPendingSave()
        }
    }

    /// Immediately persists any debounced style changes to UserDefaults and `project.json`.
    func flushPendingSave() {
        pendingStyleSaveTask?.cancel()
        pendingStyleSaveTask = nil
        guard styleSaveDirty else { return }
        styleSaveDirty = false
        let styleToSave = pendingStyleValue ?? defaultStyle
        let targetProjectID = pendingStyleProjectID
        pendingStyleProjectID = nil
        pendingStyleValue = nil
        VideoStyle.lastUsed = styleToSave
        if let project = state.project, let targetProjectID, project.id == targetProjectID {
            do {
                try state.store.save(project)
            } catch {
                state.message = "Cannot save project: \(error.localizedDescription)"
            }
        } else if let targetProjectID, var previous = try? state.store.load(id: targetProjectID) {
            previous.style = styleToSave
            try? state.store.save(previous)
        }
    }

    var style: VideoStyle { state.project?.style ?? defaultStyle }

    func undo() {
        guard canEdit, let last = undoStack.popLast(), let project = state.project else { return }
        lastEditKey = nil
        redoStack.append((project.clips, Date()))
        if redoStack.count > 100 { redoStack.removeFirst() }
        let restored = reconcileSnapshot(last, against: project)
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
        state.updateProject { $0.clips = restored }
    }

    func redo() {
        guard canEdit, let next = redoStack.popLast(), let project = state.project else { return }
        lastEditKey = nil
        undoStack.append((project.clips, Date()))
        if undoStack.count > 100 { undoStack.removeFirst() }
        let restored = reconcileSnapshot(next, against: project)
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
        state.updateProject { $0.clips = restored }
    }

    private func reconcileSnapshot(_ snapshot: (clips: [Clip], date: Date), against project: Project) -> [Clip] {
        // The snapshot's edits, but each file's recording state as it is now:
        // a clip that was still finishing has completed since (or failed and
        // lost its file), so take status and duration from the current
        // entries of that file, and drop entries whose file is gone.
        let current = Dictionary(project.clips.map { ($0.fileName, ($0.status, $0.duration)) }, uniquingKeysWith: { a, _ in a })
        let folder = state.store.clipsFolder(for: project.id)
        let restored: [Clip] = snapshot.clips.compactMap { clip in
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
        // Keep clips recorded after that snapshot.
        let known = Set(restored.map(\.id))
        let newer = project.clips.filter { !known.contains($0.id) && $0.createdAt > snapshot.date }
        return restored + newer
    }

    private func pruneStack(
        _ stack: [(clips: [Clip], date: Date)],
        removing fileName: String,
        currentClips: [Clip]
    ) -> [(clips: [Clip], date: Date)] {
        var pruned: [(clips: [Clip], date: Date)] = []
        for entry in stack {
            let filtered = entry.clips.filter { $0.fileName != fileName }
            if pruned.last?.clips == filtered { continue }
            pruned.append((filtered, entry.date))
        }
        while pruned.last?.clips == currentClips {
            pruned.removeLast()
        }
        return pruned
    }

    /// Reorders `project.clips` so `id` lands at `targetIndex` among `editedClips`
    /// while preserving any deleted or still-recording entries in place.
    func moveClip(id: UUID, toEditedIndex targetIndex: Int) {
        edit { clips in
            let editedSlots = clips.indices.filter {
                let clip = clips[$0]
                return clip.status == .complete && !clip.isDeleted && clip.editedDuration > 0
            }
            guard editedSlots.count > 1 else { return }
            var edited = editedSlots.map { clips[$0] }
            guard let fromIndex = edited.firstIndex(where: { $0.id == id }) else { return }
            let clamped = max(0, min(targetIndex, edited.count - 1))
            guard clamped != fromIndex else { return }
            let moved = edited.remove(at: fromIndex)
            edited.insert(moved, at: clamped)
            for (slot, clip) in zip(editedSlots, edited) {
                clips[slot] = clip
            }
        }
    }

    /// Moves a single selected clip left (`-1`) or right (`+1`) in `editedClips`.
    func moveSelectedClip(by delta: Int) {
        guard canEdit, delta != 0, selectedClipIDs.count == 1, let id = selectedClipIDs.first,
              let edited = state.project?.editedClips,
              let currentIndex = edited.firstIndex(where: { $0.id == id }) else { return }
        let targetIndex = currentIndex + delta
        guard edited.indices.contains(targetIndex) else { return }
        moveClip(id: id, toEditedIndex: targetIndex)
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

    /// Moves the playhead to the start of the previous or next clip (or the
    /// start or end of the video), like ↑/↓ in most video editors.
    func jumpToClipEdge(forward: Bool) {
        let clips = project?.editedClips ?? []
        var edges = [0.0]
        for clip in clips { edges.append((edges.last ?? 0) + clip.editedDuration) }
        let now = player.time
        let target = forward
            ? edges.first { $0 > now + 0.01 } ?? player.duration
            : edges.last { $0 < now - 0.01 } ?? 0
        player.pause()
        player.seek(to: min(max(0, target), player.duration))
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
        guard !selectedClipIDs.isEmpty else { return }
        let ids = selectedClipIDs
        edit { $0.removeAll { ids.contains($0.id) } }
        clearSelection()
    }

    /// Splits the clip under the playhead into two entries of the same file.
    func splitAtPlayhead() {
        guard canEdit, let (clip, offset) = clipAtPlayhead() else { return }
        let at = clip.sourceTime(atEditedOffset: offset)
        guard at - clip.trimIn > Clip.minimumPiece, clip.playEnd - at > Clip.minimumPiece else { return }
        var first = clip
        first.trimOut = at
        first.cuts = first.cuts.filter { $0.end > first.trimIn && $0.start < first.playEnd }
        var second = clip
        second.id = UUID()
        second.trimIn = at
        second.cuts = second.cuts.filter { $0.end > second.trimIn && $0.start < second.playEnd }
        guard first.editedDuration >= Clip.minimumPiece, second.editedDuration >= Clip.minimumPiece else { return }
        edit { clips in
            guard let index = clips.firstIndex(where: { $0.id == clip.id }) else { return }
            clips[index] = first
            clips.insert(second, at: index + 1)
        }
        selectedClipID = second.id
    }

    /// Removes the part of the clip under the playhead before (or after) the
    /// playhead. Does nothing if the playhead is at an edge or less than a
    /// frame would remain or be removed.
    func trimAtPlayhead(keepAfter: Bool) {
        guard canEdit, let (clip, offset) = clipAtPlayhead(), let start = startTime(of: clip.id) else { return }
        guard offset > 0, offset < clip.editedDuration else { return }
        let at = clip.sourceTime(atEditedOffset: offset)
        var trimmed = clip
        if keepAfter { trimmed.trimIn = at } else { trimmed.trimOut = at }
        trimmed.cuts = trimmed.cuts.filter { $0.end > trimmed.trimIn && $0.start < trimmed.playEnd }
        let kept = keepAfter ? clip.playEnd - at : at - clip.trimIn
        let removed = keepAfter ? at - clip.trimIn : clip.playEnd - at
        guard removed >= Clip.minimumPiece, kept >= Clip.minimumPiece, trimmed.editedDuration >= Clip.minimumPiece else { return }
        edit { clips in
            if let index = clips.firstIndex(where: { $0.id == clip.id }) { clips[index] = trimmed }
        }
        let newDuration = project?.editedDuration ?? 0
        if keepAfter {
            player.seek(to: min(start, newDuration))
        } else {
            player.seek(to: min(max(player.time, 0), newDuration))
        }
    }

    func setSpeed(_ speed: Double, for ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        edit { clips in
            for index in clips.indices where ids.contains(clips[index].id) {
                clips[index].speed = speed
            }
        }
    }

    func setSpeed(_ speed: Double, for id: UUID) {
        setSpeed(speed, for: Set([id]))
    }

    func setLayout(_ layout: ClipLayout?, for ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        edit { clips in
            for index in clips.indices where ids.contains(clips[index].id) {
                clips[index].layoutOverride = layout
            }
        }
    }

    func setLayout(_ layout: ClipLayout?, for id: UUID) {
        setLayout(layout, for: Set([id]))
    }

    /// Turns auto-zoom on or off for clips `ids`. A clip that matches the
    /// project's setting just follows it (so changing the project later
    /// changes it too); only a clip that differs keeps its own setting.
    func setAutoZoom(on: Bool, for ids: Set<UUID>) {
        setAutoZoom(on == style.autoZoomEnabled ? nil : on, for: ids)
    }

    /// Whether auto-zoom runs on `clip` (its own setting, else the project's).
    func autoZoomIsOn(_ clip: Clip) -> Bool { clip.autoZoomOverride ?? style.autoZoomEnabled }

    func setAutoZoom(_ override: Bool?, for ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        edit { clips in
            for index in clips.indices where ids.contains(clips[index].id) {
                clips[index].autoZoomOverride = override
            }
        }
    }

    /// Turns the microphone and/or Mac audio of clips `ids` off or back on.
    func setMuted(microphone: Bool? = nil, systemAudio: Bool? = nil, for ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        edit { clips in
            for index in clips.indices where ids.contains(clips[index].id) {
                if let microphone { clips[index].microphoneMuted = microphone }
                if let systemAudio { clips[index].systemAudioMuted = systemAudio }
            }
        }
    }

    func setAutoZoom(_ override: Bool?, for id: UUID) {
        setAutoZoom(override, for: Set([id]))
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

    /// Restores a single previously cut silence/filler range on a clip, leaving
    /// all other cuts intact (undoable).
    func restoreCut(clipID: UUID, range: ClipRange) {
        edit { clips in
            guard let index = clips.firstIndex(where: { $0.id == clipID }) else { return }
            clips[index].cuts.removeAll { cut in
                cut.end > range.start + 0.001 && cut.start < range.end - 0.001
            }
        }
    }

    /// Restores all cuts on a clip (undoable).
    func clearAllCuts(clipID: UUID) {
        edit { clips in
            guard let index = clips.firstIndex(where: { $0.id == clipID }), !clips[index].cuts.isEmpty else { return }
            clips[index].cuts.removeAll()
        }
    }

    // MARK: Keyboard

    /// Space plays or pauses, Delete removes the selected clip, S splits at
    /// the playhead, Command-Z undoes, Command-Shift-Z redoes. Ignored in modals,
    /// sheets, popovers, secondary windows, or while interacting with text/slider/menu controls.
    func installKeyboardShortcuts() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard let self,
                      !self.showsProjects,
                      NSApp.modalWindow == nil,
                      let window = event.window,
                      window == NSApp.mainWindow,
                      window.attachedSheet == nil else {
                    return false
                }
                let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
                let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
                let code = event.keyCode
                if let responder = window.firstResponder {
                    if responder is NSText { return false }
                    if responder is NSSlider {
                        // Let the slider handle navigation keys; editor shortcuts still work.
                        let sliderCodes: Set<UInt16> = [115, 116, 119, 121, 123, 124, 125, 126]
                        if sliderCodes.contains(code) { return false }
                    }
                    if responder is NSPopUpButton {
                        // Let the popup button handle Space, Return/Enter, and arrow keys.
                        let popupCodes: Set<UInt16> = [36, 49, 76, 123, 124, 125, 126]
                        if popupCodes.contains(code) { return false }
                    }
                }
                return self.handleKey(code: code, key: key, modifiers: modifiers)
            }
            return handled ? nil : event
        }
    }

    func handleKey(code: UInt16, key: String, modifiers: NSEvent.ModifierFlags) -> Bool {
        let modifiers = modifiers.intersection([.command, .option, .control, .shift])
        let key = key.lowercased()
        if modifiers == [.command, .shift], key == "z" {
            redo()
            return true
        }
        if modifiers == .command {
            if key == "z" {
                undo()
                return true
            }
            if key == "a", canEdit, !(state.project?.editedClips.isEmpty ?? true) {
                selectAllClips()
                return true
            }
            return false
        }
        if modifiers == .option, canEdit, selectedClipIDs.count == 1 {
            if code == 123 {
                moveSelectedClip(by: -1)
                return true
            }
            if code == 124 {
                moveSelectedClip(by: 1)
                return true
            }
            return false
        }
        if modifiers == .shift, canEdit, showsProject {
            if code == 123 {
                player.seek(to: max(0, player.time - 1.0))
                return true
            }
            if code == 124 {
                player.seek(to: min(player.duration, player.time + 1.0))
                return true
            }
            return false
        }
        guard modifiers.isEmpty, canEdit else { return false }
        switch code {
        case 49:  // space
            if showsProject { player.togglePlay() }
            return true
        case 51, 117:  // delete, forward delete
            deleteSelected()
            return true
        case 53:  // escape
            guard !selectedClipIDs.isEmpty else { return false }
            clearSelection()
            return true
        case 123:  // left arrow
            if showsProject {
                player.pause()
                player.seek(to: max(0, player.time - 1.0 / 30.0))
            }
            return true
        case 124:  // right arrow
            if showsProject {
                player.pause()
                player.seek(to: min(player.duration, player.time + 1.0 / 30.0))
            }
            return true
        case 126, 125:  // up, down arrow: previous / next clip start
            if showsProject { jumpToClipEdge(forward: code == 125) }
            return true
        default:
            switch key {
            case "s":
                splitAtPlayhead()
                return true
            case "[":
                trimAtPlayhead(keepAfter: true)
                return true
            case "]":
                trimAtPlayhead(keepAfter: false)
                return true
            case "t":
                toggleTranscript()
                return true
            case "c":
                editStyle { $0.captionsEnabled.toggle() }
                return true
            case "v":
                guard state.mode.capturesCamera, !(state.project?.editedClips.isEmpty ?? true) else { return false }
                showsCamera.toggle()
                return true
            default:
                return false
            }
        }
    }

    // MARK: Export

    var canExport: Bool {
        (state.phase == .idle || state.phase == .paused) && exportProgress == nil
            && state.countdown == nil && state.importingCount == 0 && !(project?.editedClips.isEmpty ?? true)
    }

    private static let lastExportFolderKey = "gild.lastExportFolder"

    /// Asks where to save and exports. The project is kept; the export
    /// banner offers to delete it.
    func export() {
        guard canExport, let project else { return }
        player.pause()
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.nameFieldStringValue = "\(project.name).mp4"
        // The folder of the last export, else Movies.
        let lastFolder = UserDefaults.standard.string(forKey: Self.lastExportFolderKey)
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            .flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
        panel.directoryURL = lastFolder ?? FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        UserDefaults.standard.set(url.deletingLastPathComponent().path, forKey: Self.lastExportFolderKey)
        exportTask?.cancel()
        let taskID = UUID()
        exportTaskID = taskID
        exportTask = Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.export(to: url, deleteProject: false)
            if self.exportTaskID == taskID {
                self.exportTask = nil
                self.exportTaskID = nil
            }
        }
    }

    /// Cancels an active export, resets progress, and optionally resumes live capture.
    func cancelExport(resumeCapture: Bool = true) {
        guard exportProgress != nil || exportTask != nil else { return }
        exportTask?.cancel()
        exportProgress = nil
        let isSelfTest = CommandLine.arguments.contains { $0.hasPrefix("--selftest") }
        if resumeCapture && !isSelfTest {
            Task { await state.setCapturePausedForExport(false) }
        }
    }

    /// Waits briefly for a cancelled export task to finish cleaning up its temporary file.
    func waitForExportCleanup() async {
        await exportTask?.value
    }

    /// Returns the export's duration in seconds, or nil if it failed (the
    /// project is then kept).
    @discardableResult
    func export(to url: URL, deleteProject: Bool = true) async -> Double? {
        guard exportProgress == nil, state.phase == .idle || state.phase == .paused,
              state.countdown == nil, state.importingCount == 0 else { return nil }
        flushPendingSave()
        exportBanner = nil
        player.pause()
        exportGeneration += 1
        let generation = exportGeneration
        exportProgress = 0
        state.isExporting = true
        defer {
            // A cancelled run ending after a newer one started leaves it alone.
            if exportGeneration == generation {
                exportProgress = nil
                state.isExporting = false
            }
        }

        if state.phase == .paused { state.stop() }
        let finishDeadline = ContinuousClock.now + .seconds(15)
        while state.finishingCount > 0 && ContinuousClock.now < finishDeadline {
            if Task.isCancelled { return nil }
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard !Task.isCancelled else { return nil }
        guard state.finishingCount == 0 else {
            state.message = "Timed out waiting for recorded clips to finish saving."
            return nil
        }
        guard let project = state.project, !project.editedClips.isEmpty else { return nil }

        let isSelfTest = CommandLine.arguments.contains { $0.hasPrefix("--selftest") }
        if !isSelfTest {
            await state.setCapturePausedForExport(true)
        }
        defer {
            if !isSelfTest && !Task.isCancelled {
                Task { await state.setCapturePausedForExport(false) }
            }
        }
        guard !Task.isCancelled else { return nil }

        let needsTranscripts = project.style.captionsEnabled || exportSRT
        if needsTranscripts {
            TranscriptionService.shared.load(project: project, store: state.store)
            let clipNames = Set(project.editedClips.map(\.fileName))
            if TranscriptionService.shared.hasPendingJobs(for: project.id, clipFileNames: clipNames) {
                let waitingMessage = "Waiting for captions to finish transcribing…"
                state.message = waitingMessage
                let deadline = Date().addingTimeInterval(15)
                while TranscriptionService.shared.hasPendingJobs(for: project.id, clipFileNames: clipNames),
                      Date() < deadline,
                      !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(100))
                }
                if state.message == waitingMessage {
                    state.message = nil
                }
            }
        }
        guard !Task.isCancelled else { return nil }

        guard let currentProject = state.project, currentProject.id == project.id,
              !currentProject.editedClips.isEmpty else { return nil }
        let exportStore = state.store
        let resolvedCues = resolveCaptions(for: currentProject, includeWhenDisabled: exportSRT)
        let missingTranscripts: Bool
        if needsTranscripts {
            let folder = state.store.folder(for: currentProject.id)
            let diskTranscripts = CaptionBuilder.loadTranscripts(for: currentProject.editedClips, projectFolder: folder)
            missingTranscripts = currentProject.editedClips.contains { clip in
                TranscriptionService.shared.transcript(of: clip, in: currentProject.id) == nil
                    && diskTranscripts[clip.fileName] == nil
            }
        } else {
            missingTranscripts = false
        }

        let start = Date()
        var exportNotice: String?
        do {
            try Task.checkCancellation()
            let video = try await EditedVideo.build(clips: currentProject.editedClips, folder: state.store.clipsFolder(for: currentProject.id))
            try Task.checkCancellation()
            exportNotice = try await Exporter.export(
                video,
                style: currentProject.style,
                captions: resolvedCues,
                to: url,
                hevc: exportsHEVC,
                size: exports4K ? Exporter.uhd : EditedVideo.canvas,
                exportSRT: exportSRT
            ) { [weak self] progress in
                if self?.exportProgress != nil, self?.exportGeneration == generation {
                    self?.exportProgress = progress
                }
            }
        } catch is CancellationError {
            return nil
        } catch {
            if Task.isCancelled { return nil }
            let nsError = error as NSError
            let detail = [nsError.localizedDescription, nsError.localizedFailureReason].compactMap { $0 }.joined(separator: " — ")
            state.message = "Export failed (\(nsError.domain) \(nsError.code)): \(detail) Your clips are kept."
            return nil
        }
        let seconds = Date().timeIntervalSince(start)
        state.message = nil
        if !deleteProject, state.project?.id == currentProject.id {
            state.updateProject { $0.exportedAt = Date() }
        }
        if deleteProject {
            do {
                try state.deleteExportedProject(id: currentProject.id, store: exportStore)
                if state.project == nil {
                    projectChanged()
                    showsCamera = false
                }
            } catch {
                state.message = "Exported, but the recording files could not be deleted: \(error.localizedDescription)"
            }
        }
        if missingTranscripts && state.message == nil {
            state.message = "Exported without captions (transcript not ready)."
        }
        if let exportNotice, state.message == nil {
            state.message = exportNotice
        }
        exportBanner = url
        return seconds
    }

    private var backgroundsFolder: URL {
        ProjectStore.appSupportFolder.appendingPathComponent("Backgrounds", isDirectory: true)
    }

    /// Lets the user pick a background picture; it is copied next to the
    /// app's projects so later projects can keep using it.
    func chooseBackgroundImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK, let source = panel.url else { return }
        let folder = backgroundsFolder
        let target = folder.appendingPathComponent(UUID().uuidString + "-" + source.lastPathComponent)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: source, to: target)
            editStyle { $0.backgroundImagePath = target.path }
            flushPendingSave()
            pruneUnusedBackgroundImages()
        } catch {
            state.message = "Cannot use that picture: \(error.localizedDescription)"
        }
    }

    /// Deletes a project with everything it owns (clips, transcripts, cursor
    /// data, edits, and background pictures no other project uses). Exported
    /// videos are not touched. With no project left open, shows the projects.
    func deleteProjectCompletely(id: UUID) {
        let wasOpen = state.project?.id == id
        let background = (wasOpen ? state.project : try? state.store.load(id: id))?.style.backgroundImagePath
        do {
            // Nothing else opens in its place: the user picks from the projects.
            try state.deleteProject(id: id, openNext: false)
        } catch {
            state.message = "Cannot delete project: \(error.localizedDescription)"
            return
        }
        if wasOpen {
            exportBanner = nil
            projectChanged()
            showsProjects = true
        }
        // Its own background picture goes now (if nothing else uses it), not
        // after the usual 30-day grace for pictures.
        pruneUnusedBackgroundImages(removingNow: background.map { [$0] } ?? [])
    }

    /// Writes the project now (it also saves itself after every change).
    func saveProject() {
        guard state.project != nil else { return }
        flushPendingSave()
        let note = "Project saved. Gild reopens it next time."
        state.message = note
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            if self?.state.message == note { self?.state.message = nil }
        }
    }

    /// Puts every Look setting back to Gild's defaults (new projects start
    /// with it too); audio, captions, speed and watermark stay as they are.
    func resetLook() {
        editStyle { $0 = $0.withDefaultLook }
        flushPendingSave()
        pruneUnusedBackgroundImages()
    }

    /// Clears the chosen background image and prunes unreferenced files from `Backgrounds/`.
    func removeBackgroundImage() {
        editStyle { $0.backgroundImagePath = nil }
        flushPendingSave()
        pruneUnusedBackgroundImages()
    }

    /// Deletes pictures in `Backgrounds/` only when no project it can read
    /// uses them, the last used style does not, and they are older than 30
    /// days (a project in a previously used folder or on an unplugged drive
    /// may still need them). Skips pruning if any projects folder cannot be
    /// listed or any project cannot be decoded.
    private func pruneUnusedBackgroundImages(removingNow: Set<String> = []) {
        let fm = FileManager.default
        let folder = backgroundsFolder
        let dateKeys: Set<URLResourceKey> = [.contentModificationDateKey, .creationDateKey, .attributeModificationDateKey]
        guard let files = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(dateKeys)) else { return }
        var referenced = Set<String>()
        func keep(_ path: String?) {
            guard let path, !path.isEmpty else { return }
            referenced.insert(URL(fileURLWithPath: path).standardizedFileURL.path)
        }
        keep(VideoStyle.lastUsed.backgroundImagePath)
        keep(defaultStyle.backgroundImagePath)
        keep(state.project?.style.backgroundImagePath)
        var roots: [URL] = [state.store.root, ProjectStore.standardRoot]
        if let customRoot = ProjectStore.customRoot {
            roots.append(customRoot)
        }
        var visitedRoots = Set<String>()
        for root in roots {
            let rootPath = root.standardizedFileURL.path
            guard visitedRoots.insert(rootPath).inserted else { continue }
            // The default folder may simply not exist yet; any other root
            // that cannot be listed (e.g. an unmounted drive) stops pruning.
            if root == ProjectStore.standardRoot, !fm.fileExists(atPath: root.path) { continue }
            guard let folders = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
            let store = ProjectStore(root: root)
            for projectFolder in folders {
                guard let id = UUID(uuidString: projectFolder.lastPathComponent),
                      fm.fileExists(atPath: projectFolder.appendingPathComponent("project.json").path) else { continue }
                guard let project = try? store.load(id: id) else { return }
                keep(project.style.backgroundImagePath)
            }
        }
        let cutoff = Date().addingTimeInterval(-30 * 24 * 3600)
        let immediate = Set(removingNow.map { URL(fileURLWithPath: $0).standardizedFileURL.path })
        for file in files where !referenced.contains(file.standardizedFileURL.path) {
            if immediate.contains(file.standardizedFileURL.path) {
                try? fm.removeItem(at: file)
                continue
            }
            guard let values = try? file.resourceValues(forKeys: dateKeys) else { continue }
            let newest = [values.contentModificationDate, values.creationDate, values.attributeModificationDate]
                .compactMap { $0 }.max()
            guard let newest, newest < cutoff else { continue }
            try? fm.removeItem(at: file)
        }
    }
}
