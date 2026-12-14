import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

/// The single window: recording controls on top, the preview in the middle,
/// the timeline at the bottom and the inspector on the right.
struct MainView: View {
    let editor: Editor
    @Environment(\.colorScheme) private var colorScheme
    @ViewState private var isDropTargeted = false

    var body: some View {
        let theme = Theme(colorScheme: colorScheme)
        VStack(spacing: 0) {
            TopBar(editor: editor, state: editor.state, theme: theme)
            Rectangle().fill(theme.divider).frame(height: 1)
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    PreviewArea(editor: editor, theme: theme)
                        .padding([.horizontal, .top], 16)
                    TransportBar(editor: editor, theme: theme)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                    ClipTimeline(editor: editor)
                        .padding([.horizontal, .bottom], 16)
                }
                Rectangle().fill(theme.divider).frame(width: 1)
                Inspector(editor: editor)
                    .frame(width: 300)
            }
        }
        .frame(minWidth: 1100, minHeight: 720)
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.accentColor, lineWidth: 3)
                    .overlay {
                        Label("Add to the timeline", systemImage: "film.stack")
                            .font(.title3.weight(.semibold))
                            .padding(.horizontal, 16).padding(.vertical, 10)
                            .background(.regularMaterial, in: Capsule())
                    }
                    .padding(4)
                    .allowsHitTesting(false)
            }
        }
        // Videos recorded elsewhere, dropped from Finder, go to the end of the timeline.
        .dropDestination(for: URL.self) { urls, _ in
            let videos = urls.filter { url in
                url.isFileURL && (UTType(filenameExtension: url.pathExtension)?.conforms(to: .movie) ?? false)
            }
            guard !videos.isEmpty, editor.state.phase == .idle || editor.state.phase == .paused,
                  editor.state.countdown == nil, editor.exportProgress == nil else { return false }
            Task { await editor.state.importVideos(videos) }
            return true
        } isTargeted: { targeted in
            isDropTargeted = targeted
        }
        .background(theme.canvas)
        .background(WindowChromeConfigurator(colorScheme: colorScheme))
        .ignoresSafeArea(.container, edges: .top)
        .onAppear { editor.installKeyboardShortcuts() }
        .onChange(of: TranscriptionService.shared.revision) { _, _ in
            editor.refreshCaptionsIfNeeded()
        }
    }
}

// MARK: Top bar

private struct TopBar: View {
    let editor: Editor
    @Bindable var state: AppState
    let theme: Theme

    @ViewState private var showsProjects = false
    @ViewState private var showsCaptureOptions = false
    @ViewState private var showsShortcuts = false
    private var systemEffects: SystemCaptureEffects { .shared }

    var body: some View {
        HStack(spacing: 10) {
            sources
            Spacer(minLength: 8)
            MicMeter(state: state)
            ElapsedTime(state: state)
                .frame(minWidth: 44, alignment: .trailing)
            recordButtons
            Rectangle().fill(theme.divider).frame(width: 1, height: 20)
            exportButton
            shortcutsButton
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(WindowDragArea())
    }

    private var sources: some View {
        let locked = state.phase == .recording || state.phase == .starting || state.countdown != nil
            || editor.exportProgress != nil
        let projectsLocked = (state.phase != .idle && state.phase != .paused) || editor.exportProgress != nil
        return HStack(spacing: 8) {
            Button {
                showsProjects.toggle()
            } label: {
                Image(systemName: "folder")
                    .frame(width: 24, height: 22)
            }
            .buttonStyle(.bordered)
            .disabled(projectsLocked)
            .help(state.project.map { "Projects — \($0.name) (⌘N: new project)" } ?? "Projects (⌘N: new project)")
            .popover(isPresented: $showsProjects, arrowEdge: .bottom) {
                ProjectsPopover(state: state, theme: theme, isPresented: $showsProjects)
            }

            Picker("Mode", selection: $state.mode) {
                ForEach(RecordingMode.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .disabled(locked)

            if state.mode.capturesScreen {
                Picker(selection: $state.selectedScreenID) {
                    ForEach(state.screenChoices) { Text($0.title).tag(Optional($0.id)) }
                } label: {
                    Image(systemName: "display")
                }
                .frame(maxWidth: 165)
                .disabled(locked)
                .help("Screen, window or area to record (⌃⌥⌘A from any app: drag an area and record it)")


                let customized = state.isCapturingDisplay
                    ? state.captureOptions.hasCustomVisibility
                    : !state.captureOptions.showCursor
                Button {
                    showsCaptureOptions.toggle()
                } label: {
                    Image(systemName: customized ? "eye.slash" : "eye")
                        .foregroundStyle(customized ? Color.accentColor : Color.primary)
                        .frame(width: 24, height: 22)
                }
                .buttonStyle(.bordered)
                .tint(customized ? .accentColor : nil)
                .disabled(locked)
                .help("Capture visibility (menu bar, Dock, notifications, cursor)")
                .popover(isPresented: $showsCaptureOptions, arrowEdge: .bottom) {
                    CaptureOptionsPopover(state: state)
                }
            }

            if state.mode.capturesCamera {
                Picker(selection: $state.selectedCameraID) {
                    ForEach(state.cameras, id: \.uniqueID) { Text($0.localizedName).tag(Optional($0.uniqueID)) }
                } label: {
                    Image(systemName: "video")
                }
                .frame(maxWidth: 155)
                .disabled(locked)
                .help("Camera")

                Button {
                    AVCaptureDevice.showSystemUserInterface(.videoEffects)
                } label: {
                    Image(systemName: "person.and.background.dotted")
                        .foregroundStyle(systemEffects.hasVideoEffect ? Color.accentColor : Color.primary)
                        .frame(width: 24, height: 22)
                }
                .buttonStyle(.bordered)
                .tint(systemEffects.hasVideoEffect ? .accentColor : nil)
                .disabled(state.selectedCameraID == nil)
                .help(systemEffects.videoEffectsHelp)
            }

            Picker(selection: $state.selectedMicrophoneID) {
                ForEach(state.microphones, id: \.uniqueID) { Text($0.localizedName).tag(Optional($0.uniqueID)) }
            } label: {
                Image(systemName: "mic")
            }
            .frame(maxWidth: 135)
            .disabled(locked)
            .help("Microphone")

            Button {
                AVCaptureDevice.showSystemUserInterface(.microphoneModes)
            } label: {
                Image(systemName: "waveform")
                    .foregroundStyle(systemEffects.hasCustomMicMode ? Color.accentColor : Color.primary)
                    .frame(width: 24, height: 22)
            }
            .buttonStyle(.bordered)
            .tint(systemEffects.hasCustomMicMode ? .accentColor : nil)
            .help(systemEffects.micModeHelp)

            Button {
                Task {
                    await state.refreshSources()
                    await state.applySources()
                }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .disabled(locked)
            .help("Refresh screens, windows, cameras and microphones")
        }
        .onChange(of: state.mode) { if state.phase != .starting { Task { await state.applySources() } } }
        .onChange(of: state.selectedScreenID) { if state.phase != .starting { Task { await state.applySources() } } }
        .onChange(of: state.selectedCameraID) { if state.phase != .starting { Task { await state.applySources() } } }
        .onChange(of: state.selectedMicrophoneID) { if state.phase != .starting { Task { await state.applySources() } } }
    }

    @ViewBuilder private var recordButtons: some View {
        HStack(spacing: 6) {
            Button {
                state.countdownEnabled.toggle()
            } label: {
                Image(systemName: "timer")
                    .foregroundStyle(state.countdownEnabled ? Color.accentColor : Color.primary)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.bordered)
            .tint(state.countdownEnabled ? .accentColor : nil)
            .help(state.countdownEnabled
                ? "3-second countdown before recording: on (cancel with ⌃⌥⌘R)"
                : "3-second countdown before recording: off")

            switch state.phase {
            case _ where state.countdown != nil:
                Button { state.cancelCountdown() } label: {
                    Label("Cancel (\(state.countdown ?? 0))", systemImage: "xmark.circle")
                        .monospacedDigit()
                }
                .buttonStyle(.borderedProminent).tint(.orange)
                .help("Cancel the countdown (⌃⌥⌘R)")
            case .starting, .idle:
                Button { state.record() } label: { Label("Record", systemImage: "record.circle") }
                    .buttonStyle(.borderedProminent).tint(.red)
                    .disabled(!state.canRecord || editor.exportProgress != nil)
                    .help("Record (⌃⌥⌘R, from any app)")
            case .recording:
                Button { state.stop() } label: {
                    Label("Stop", systemImage: "stop.fill")
                        .foregroundStyle(.black)
                }
                .buttonStyle(.borderedProminent)
                .tint(.yellow)
                .help("Stop recording (⌃⌥⌘R, from any app)")
            case .paused:
                Button { state.resume() } label: { Label("Record", systemImage: "record.circle") }
                    .buttonStyle(.borderedProminent).tint(.red)
                    .disabled(!state.isCaptureReady || editor.exportProgress != nil)
                    .help("Record the next clip (⌃⌥⌘R, from any app)")
            }
            Button { state.discardLast() } label: { Label("Discard last", systemImage: "trash") }
                .disabled(!state.canDiscard || state.countdown != nil || editor.exportProgress != nil)
                .help("Discard the clip being recorded, or the last recorded take (⌃⌥⌘D)")
        }
    }

    private var exportButton: some View {
        HStack(spacing: 6) {
            Button { editor.export() } label: {
                if let progress = editor.exportProgress {
                    HStack(spacing: 6) {
                        ProgressView(value: progress).frame(width: 56)
                        Text("\(Int(progress * 100))%").monospacedDigit()
                    }
                } else {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(!editor.canExport)
            .help(editor.keepClipsAfterExport
                ? "Save the finished video as MP4 (⌘E)"
                : "Save the finished video as MP4; the recorded clips are then deleted (⌘E)")

            if editor.exportProgress != nil {
                Button("Cancel") {
                    editor.cancelExport()
                }
                .buttonStyle(.bordered)
                .help("Cancel export")
            }
        }
    }

    private var shortcutsButton: some View {
        Button {
            showsShortcuts.toggle()
        } label: {
            Image(systemName: "keyboard")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
        }
        .buttonStyle(.borderless)
        .help("Keyboard shortcuts")
        .popover(isPresented: $showsShortcuts, arrowEdge: .bottom) {
            ShortcutsPopover()
        }
    }
}

private struct ProjectsPopover: View {
    let state: AppState
    let theme: Theme
    @Binding var isPresented: Bool

    @ViewState private var projects: [Project] = []
    @ViewState private var hoveredID: UUID?
    @ViewState private var renamingID: UUID?
    @ViewState private var renameText = ""
    @ViewState private var confirmingDeleteID: UUID?
    @FocusState private var isRenameFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Projects")
                    .font(.headline)
                Spacer()
                Button {
                    if state.createNewProject() != nil {
                        projects = state.availableProjects()
                    }
                } label: {
                    Label("New Project", systemImage: "plus")
                }
                .controlSize(.small)
            }

            if projects.isEmpty {
                Text("No saved projects yet. Click New Project or Record to start one.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 12)
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(spacing: 4) {
                        ForEach(projects) { project in
                            projectRow(project)
                        }
                    }
                }
                .frame(maxHeight: 260)
            }

            Rectangle().fill(theme.divider).frame(height: 1)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("FOLDER")
                        .font(.system(size: 10, weight: .semibold))
                        .tracking(0.6)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if state.hasCustomProjectsFolder {
                        Button("Reset") {
                            state.resetProjectsFolder()
                            projects = state.availableProjects()
                        }
                        .buttonStyle(.plain)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .help("Reset to default Application Support folder")
                    }
                    Button("Change…") {
                        isPresented = false
                        DispatchQueue.main.async {
                            state.chooseProjectsFolder()
                        }
                    }
                    .controlSize(.mini)
                }

                Button {
                    state.revealProjectsFolder()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "folder")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Text(state.store.displayPath)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 2)
                        Image(systemName: "arrow.up.forward.square")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Open projects folder in Finder")
            }
        }
        .padding(14)
        .frame(width: 300)
        .onAppear { projects = state.availableProjects() }
        .onChange(of: state.project?.id) { _, _ in
            projects = state.availableProjects()
        }
        .onChange(of: state.store.root) { _, _ in
            projects = state.availableProjects()
        }
    }

    private func projectRow(_ project: Project) -> some View {
        let isActive = state.project?.id == project.id
        let clipCount = project.editedClips.count
        let hovered = hoveredID == project.id
        let isRenaming = renamingID == project.id
        let isConfirmingDelete = confirmingDeleteID == project.id

        return HStack(spacing: 6) {
            if isRenaming {
                TextField("Project name", text: $renameText)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .focused($isRenameFocused)
                    .onAppear { isRenameFocused = true }
                    .onSubmit { commitRename(project.id) }
                    .onExitCommand { cancelRename() }
                Button("Cancel") { cancelRename() }
                    .controlSize(.small)
                    .keyboardShortcut(.cancelAction)
                Button("Save") { commitRename(project.id) }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .disabled(renameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } else if isConfirmingDelete {
                Text("Delete \"\(project.name)\"?")
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                Button("Cancel") { confirmingDeleteID = nil }
                    .controlSize(.small)
                    .keyboardShortcut(.cancelAction)
                Button("Delete", role: .destructive) {
                    confirmingDeleteID = nil
                    do {
                        try state.deleteProject(id: project.id)
                        projects = state.availableProjects()
                    } catch {
                        state.message = "Cannot delete project: \(error.localizedDescription)"
                    }
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .tint(.red)
            } else {
                Button {
                    state.switchProject(to: project.id)
                    isPresented = false
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                            .opacity(isActive ? 1 : 0)
                            .frame(width: 14)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(project.name)
                                .font(.callout.weight(isActive ? .semibold : .regular))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Text("\(clipCount) \(clipCount == 1 ? "clip" : "clips") · \(formatTime(project.editedDuration))")
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    confirmingDeleteID = nil
                    renameText = project.name
                    renamingID = project.id
                    isRenameFocused = true
                } label: {
                    Image(systemName: "pencil")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.borderless)
                .help("Rename project")

                Button {
                    renamingID = nil
                    confirmingDeleteID = project.id
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.borderless)
                .help("Delete project")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isActive
                    ? Color.accentColor.opacity(theme.isDark ? 0.16 : 0.10)
                    : (hovered ? theme.surfaceHover : Color.clear))
        )
        .onHover { isHovering in
            hoveredID = isHovering ? project.id : (hoveredID == project.id ? nil : hoveredID)
        }
    }

    private func commitRename(_ id: UUID) {
        state.renameProject(id: id, to: renameText)
        renamingID = nil
        isRenameFocused = false
        projects = state.availableProjects()
    }

    private func cancelRename() {
        renamingID = nil
        isRenameFocused = false
    }
}

private struct CaptureOptionsPopover: View {
    let state: AppState

    var body: some View {
        let recording = state.phase == .recording
        let displayOnlyDisabled = recording || !state.isCapturingDisplay
        VStack(alignment: .leading, spacing: 10) {
            Text(state.isCapturingDisplay ? "Show in Recording" : "Window Capture")
                .font(.headline)
            VStack(alignment: .leading, spacing: 8) {
                Group {
                    Toggle("Gild app", isOn: Binding(
                        get: { !state.captureOptions.hideApp },
                        set: { value in state.updateCaptureOptions { $0.hideApp = !value } }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    optionToggle("Menu bar", keyPath: \.showMenuBar)
                    optionToggle("Dock & ⌘Tab switcher", keyPath: \.showDockAndSwitcher)
                    optionToggle("Notifications", keyPath: \.showNotifications)
                    optionToggle("Control Center & Spotlight", keyPath: \.showControlCenterAndSpotlight)
                }
                .disabled(displayOnlyDisabled)
                optionToggle("Mouse cursor", keyPath: \.showCursor)
                    .disabled(recording)
            }
            if recording {
                Text("Stop recording to change what's shown.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !state.isCapturingDisplay {
                Text("Display toggles apply when capturing a display or an area.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Turn items off to hide them (turning Menu bar off also crops the notch strip).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(width: 260)
    }

    private func optionToggle(_ title: String, keyPath: WritableKeyPath<ScreenCaptureOptions, Bool>) -> some View {
        Toggle(title, isOn: Binding(
            get: { state.captureOptions[keyPath: keyPath] },
            set: { value in state.updateCaptureOptions { $0[keyPath: keyPath] = value } }
        ))
        .toggleStyle(.switch)
        .controlSize(.small)
    }
}

private struct ShortcutsPopover: View {
    private struct Group: Identifiable {
        let title: String
        let note: String?
        let rows: [(key: String, label: String)]
        var id: String { title }
    }

    private let left: [Group] = [
        Group(title: "Recording", note: "Works from any app", rows: [
            ("⌃⌥⌘R", "Record / Stop"),
            ("⌃⌥⌘A", "Record an area"),
            ("⌃⌥⌘D", "Discard take"),
        ]),
        Group(title: "Playback", note: nil, rows: [
            ("Space", "Play / Pause"),
            ("← / →", "One frame"),
            ("⇧← / ⇧→", "One second"),
            ("↑ / ↓", "Previous / next clip"),
        ]),
        Group(title: "Editing", note: nil, rows: [
            ("S", "Split at playhead"),
            ("[", "Trim start to playhead"),
            ("]", "Trim end to playhead"),
            ("⌥← / ⌥→", "Move clip"),
            ("Delete", "Delete clips"),
            ("⌘Z / ⌘⇧Z", "Undo / Redo"),
        ]),
    ]

    private let right: [Group] = [
        Group(title: "Selection", note: nil, rows: [
            ("Click", "Select clip"),
            ("⇧ Click", "Select range"),
            ("⌘ Click", "Add / remove clip"),
            ("⌘A", "Select all"),
            ("Esc", "Clear selection"),
        ]),
        Group(title: "View", note: nil, rows: [
            ("T", "Transcript"),
            ("C", "Captions"),
            ("V", "Video / Camera"),
        ]),
        Group(title: "Project", note: nil, rows: [
            ("⌘N", "New project"),
            ("⌘E", "Export MP4"),
        ]),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Keyboard Shortcuts")
                .font(.headline)
            HStack(alignment: .top, spacing: 24) {
                column(left)
                column(right)
            }
        }
        .padding(16)
        .frame(width: 540)
    }

    private func column(_ groups: [Group]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(groups) { group in
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(group.title.uppercased())
                            .font(.system(size: 10, weight: .semibold))
                            .tracking(0.6)
                            .foregroundStyle(.secondary)
                        if let note = group.note {
                            Text(note)
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    ForEach(group.rows, id: \.key) { row in
                        HStack(spacing: 12) {
                            Text(row.label)
                                .font(.callout)
                            Spacer(minLength: 8)
                            Text(row.key)
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}

/// Recorded time of the project; ticks only while recording.
private struct ElapsedTime: View {
    let state: AppState

    var body: some View {
        if state.phase == .recording {
            SwiftUI.TimelineView(.periodic(from: .now, by: 0.5)) { context in
                HStack(spacing: 6) {
                    Circle().fill(.red).frame(width: 7, height: 7)
                    label(state.recordedSeconds(at: context.date))
                }
            }
        } else {
            label(state.recordedSeconds(at: .now)).foregroundStyle(.secondary)
        }
    }

    private func label(_ seconds: Double) -> some View {
        Text(formatTime(seconds))
            .font(.system(.callout, design: .default).monospacedDigit())
    }
}

private struct MicMeter: View {
    let state: AppState

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: state.isMicSilent ? "mic.slash" : "mic")
                .font(.system(size: 12))
                .foregroundStyle(state.isMicSilent ? .orange : .secondary)
            LevelMeter(state: state).frame(width: 56, height: 6)
            if state.isMicSilent {
                Text("Mic silent").font(.caption).foregroundStyle(.orange)
            }
        }
        .help("Microphone level")
    }
}

// MARK: Preview

private struct PreviewArea: View {
    let editor: Editor
    let theme: Theme

    var body: some View {
        let state = editor.state
        ZStack {
            Color.black
            if state.mode.capturesCamera {
                CameraPreview(session: state.engine.cameraSession, mirrored: editor.style.mirrorCamera)
            }
            if !editor.showsProject && !state.mode.capturesCamera {
                Label(
                    state.phase == .recording ? "Recording screen…" : "Screen recording ready",
                    systemImage: "display"
                )
                .font(.callout)
                .foregroundStyle(.white.opacity(0.65))
            }
            PlayerView(player: editor.player.player, isVisible: editor.showsProject)
                .allowsHitTesting(editor.showsProject)
                .transaction { $0.animation = nil }

            if state.phase == .recording {
                Label("REC", systemImage: "circle.fill")
                    .font(.caption.bold())
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(.red, in: Capsule())
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(12)
            }

            if editor.hasPendingTranscriptsForCaptions {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("Transcribing for captions…")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.9))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.black.opacity(0.72), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.15), lineWidth: 1))
                .environment(\.colorScheme, .dark)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .padding(12)
            }

            if let exportedURL = editor.exportBanner {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text("Exported")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.white)
                    Button("Reveal in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([exportedURL])
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Button("Open") {
                        NSWorkspace.shared.open(exportedURL)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Button {
                        editor.exportBanner = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.75))
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.plain)
                    .help("Dismiss")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Color.black.opacity(0.82), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 1))
                .environment(\.colorScheme, .dark)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                .padding(12)
            }
        }
        .aspectRatio(16 / 9, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(theme.previewBorder, lineWidth: 1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: Transport bar

/// Play button, playhead time, the camera/video switch and the edit buttons.
private struct TransportBar: View {
    let editor: Editor
    let theme: Theme

    var body: some View {
        let player = editor.player
        let hasClips = !(editor.project?.editedClips.isEmpty ?? true)
        let captionsOn = editor.style.captionsEnabled
        HStack(spacing: 8) {
            Button { player.togglePlay() } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .frame(width: 18, height: 18)
            }
            .disabled(!editor.showsProject)
            .help("Play or pause (Space)")

            TimeLabel(player: player, duration: player.duration)
                .fixedSize()

            if hasClips, editor.state.phase != .recording, editor.state.mode.capturesCamera {
                Picker("Preview", selection: Binding(get: { editor.showsCamera }, set: { editor.showsCamera = $0 })) {
                    Text("Video").tag(false)
                    Text("Camera").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .help("Preview the edited video or the live camera (V)")
            }

            if let message = editor.state.message ?? player.error {
                HStack(spacing: 4) {
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(message)
                    if editor.state.message != nil {
                        Button {
                            editor.state.message = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 16, height: 16)
                        }
                        .buttonStyle(.plain)
                        .help("Dismiss message")
                    }
                }
            }

            Spacer(minLength: 8)

            HStack(spacing: 4) {
                transportIconButton(
                    title: "Trim Start",
                    systemImage: "arrow.right.to.line",
                    help: "Trim start to playhead ([)",
                    disabled: !editor.canTrimAtPlayhead
                ) { editor.trimAtPlayhead(keepAfter: true) }

                transportIconButton(
                    title: "Trim End",
                    systemImage: "arrow.left.to.line",
                    help: "Trim end to playhead (])",
                    disabled: !editor.canTrimAtPlayhead
                ) { editor.trimAtPlayhead(keepAfter: false) }

                transportIconButton(
                    title: "Split",
                    systemImage: "scissors",
                    help: "Split the clip at the playhead (S)",
                    disabled: !editor.canEdit || !editor.showsProject
                ) { editor.splitAtPlayhead() }

                transportIconButton(
                    title: "Delete",
                    systemImage: "trash",
                    help: "Delete selected clips (Delete)",
                    disabled: !editor.canEdit || editor.selectedClipIDs.isEmpty
                ) { editor.deleteSelected() }

                transportIconButton(
                    title: "Undo",
                    systemImage: "arrow.uturn.backward",
                    help: "Undo the last edit (⌘Z)",
                    disabled: !editor.canEdit || !editor.canUndo
                ) { editor.undo() }

                transportIconButton(
                    title: "Redo",
                    systemImage: "arrow.uturn.forward",
                    help: "Redo (⌘⇧Z)",
                    disabled: !editor.canEdit || !editor.canRedo
                ) { editor.redo() }

                Rectangle()
                    .fill(theme.divider)
                    .frame(width: 1, height: 16)
                    .padding(.horizontal, 4)

                transportToggleButton(
                    title: "Captions",
                    systemImage: captionsOn ? "captions.bubble.fill" : "captions.bubble",
                    help: "Toggle captions (C)",
                    isActive: captionsOn,
                    disabled: !editor.canEdit
                ) { editor.editStyle { $0.captionsEnabled.toggle() } }

                transportToggleButton(
                    title: "Transcript",
                    systemImage: "text.quote",
                    help: "Toggle transcript panel (T)",
                    isActive: editor.showsTranscript,
                    disabled: false
                ) { editor.toggleTranscript() }
            }
        }
    }

    private func transportIconButton(
        title: String,
        systemImage: String,
        help: String,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .labelStyle(.iconOnly)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 26, height: 24)
        }
        .buttonStyle(.bordered)
        .disabled(disabled)
        .help(help)
    }

    private func transportToggleButton(
        title: String,
        systemImage: String,
        help: String,
        isActive: Bool,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .labelStyle(.iconOnly)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isActive ? Color.accentColor : Color.primary)
                .frame(width: 26, height: 24)
        }
        .buttonStyle(.bordered)
        .tint(isActive ? .accentColor : nil)
        .disabled(disabled)
        .help(help)
    }
}

/// "m:ss" (or "m:ss.d").
func formatTime(_ seconds: Double, tenths: Bool = false) -> String {
    let value = max(0, seconds.isFinite ? seconds : 0)
    let whole = Int(value)
    if tenths { return String(format: "%d:%02d.%d", whole / 60, whole % 60, Int((value - Double(whole)) * 10)) }
    return String(format: "%d:%02d", whole / 60, whole % 60)
}

/// "playhead / duration", updated by the player's time listener on an
/// AppKit label (no SwiftUI work while playing).
private struct TimeLabel: NSViewRepresentable {
    let player: PreviewPlayer
    let duration: Double

    func makeNSView(context: Context) -> Label {
        let label = Label(labelWithString: "")
        label.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        label.textColor = .secondaryLabelColor
        label.player = player
        label.listener = player.addTimeListener { [weak label] time in label?.show(time) }
        return label
    }

    func updateNSView(_ label: Label, context: Context) {
        label.duration = duration
        label.show(player.time)
    }

    static func dismantleNSView(_ label: Label, coordinator: ()) {
        if let id = label.listener { MainActor.assumeIsolated { label.player?.removeTimeListener(id) } }
    }

    final class Label: NSTextField {
        var duration = 0.0
        var listener: UUID?
        weak var player: PreviewPlayer?

        func show(_ time: Double) {
            // Same width for any time up to 99 minutes, so the layout never moves.
            stringValue = "\(formatTime(time, tenths: true)) / \(formatTime(duration, tenths: true))"
        }
    }
}

/// Observes macOS's native Video Effects (Portrait blur, Background replacement,
/// Studio Light, Center Stage) and Microphone Modes (Voice Isolation, Wide Spectrum).
@MainActor
@Observable
final class SystemCaptureEffects {
    static let shared = SystemCaptureEffects()

    private(set) var portraitEnabled = AVCaptureDevice.isPortraitEffectEnabled
    private(set) var backgroundEnabled = AVCaptureDevice.isBackgroundReplacementEnabled
    private(set) var studioLightEnabled = AVCaptureDevice.isStudioLightEnabled
    private(set) var centerStageEnabled = AVCaptureDevice.isCenterStageEnabled
    private(set) var micMode = AVCaptureDevice.activeMicrophoneMode

    @ObservationIgnored private var kvoProxy: KVOProxy?

    private final class KVOProxy: NSObject {
        private let keyPaths = [
            "portraitEffectEnabled",
            "backgroundReplacementEnabled",
            "studioLightEnabled",
            "centerStageEnabled",
            "activeMicrophoneMode",
        ]
        private let onChange: @Sendable () -> Void

        init(onChange: @escaping @Sendable () -> Void) {
            self.onChange = onChange
            super.init()
            for keyPath in keyPaths {
                AVCaptureDevice.addObserver(self, forKeyPath: keyPath, options: [.new], context: nil)
            }
        }

        deinit {
            for keyPath in keyPaths {
                AVCaptureDevice.removeObserver(self, forKeyPath: keyPath)
            }
        }

        override func observeValue(
            forKeyPath keyPath: String?,
            of object: Any?,
            change: [NSKeyValueChangeKey: Any]?,
            context: UnsafeMutableRawPointer?
        ) {
            onChange()
        }
    }

    private init() {
        kvoProxy = KVOProxy { [weak self] in
            Task { @MainActor in self?.sync() }
        }
    }

    private func sync() {
        portraitEnabled = AVCaptureDevice.isPortraitEffectEnabled
        backgroundEnabled = AVCaptureDevice.isBackgroundReplacementEnabled
        studioLightEnabled = AVCaptureDevice.isStudioLightEnabled
        centerStageEnabled = AVCaptureDevice.isCenterStageEnabled
        micMode = AVCaptureDevice.activeMicrophoneMode
    }

    var hasVideoEffect: Bool {
        portraitEnabled || backgroundEnabled || studioLightEnabled || centerStageEnabled
    }

    var hasCustomMicMode: Bool {
        micMode != .standard
    }

    var videoEffectSummary: String {
        var active: [String] = []
        if portraitEnabled { active.append("Blur") }
        if backgroundEnabled { active.append("Background") }
        if studioLightEnabled { active.append("Studio Light") }
        if centerStageEnabled { active.append("Center Stage") }
        return active.isEmpty ? "Off" : active.joined(separator: ", ")
    }

    var videoEffectsHelp: String {
        hasVideoEffect
            ? "macOS Camera Effects — Active: \(videoEffectSummary)"
            : "macOS Camera Effects (Portrait blur, Background / greenscreen, Studio Light)"
    }

    var micModeHelp: String {
        switch micMode {
        case .voiceIsolation: "macOS Mic Mode — Active: Voice Isolation"
        case .wideSpectrum: "macOS Mic Mode — Active: Wide Spectrum"
        default: "macOS Mic Mode (Voice Isolation, Wide Spectrum)"
        }
    }
}
