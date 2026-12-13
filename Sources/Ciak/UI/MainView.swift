import SwiftUI

/// The single window: recording controls on top, the preview in the middle,
/// the timeline at the bottom and the inspector on the right.
struct MainView: View {
    let editor: Editor
    @Environment(\.colorScheme) private var colorScheme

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
        .background(theme.canvas)
        .background(WindowChromeConfigurator(colorScheme: colorScheme))
        .ignoresSafeArea(.container, edges: .top)
        .onAppear { editor.installKeyboardShortcuts() }
        .onChange(of: TranscriptionService.shared.transcripts.count) { _, _ in
            editor.refreshCaptionsIfNeeded()
        }
    }
}

// MARK: Top bar

private struct TopBar: View {
    let editor: Editor
    @Bindable var state: AppState
    let theme: Theme

    @ViewState private var showsCaptureOptions = false
    @ViewState private var showsShortcuts = false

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
        let locked = state.phase == .recording || state.phase == .starting
        return HStack(spacing: 8) {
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
                .frame(maxWidth: 175)
                .disabled(locked)
                .help("Screen or window to record")

                let customized = state.isCapturingDisplay && state.captureOptions.hasCustomVisibility
                Button {
                    showsCaptureOptions.toggle()
                } label: {
                    Image(systemName: customized ? "eye.slash" : "eye")
                        .foregroundStyle(customized ? Color.accentColor : Color.primary)
                        .frame(width: 24, height: 22)
                }
                .buttonStyle(.bordered)
                .tint(customized ? .accentColor : nil)
                .disabled(!state.isCapturingDisplay)
                .help(state.isCapturingDisplay ? "Display capture visibility (menu bar, Dock, ⌘Tab, notifications)" : "Capture visibility applies to display recordings")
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
                .frame(maxWidth: 190)
                .disabled(locked)
                .help("Camera")
            }

            Button {
                Task { await state.refreshSources() }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .disabled(locked)
            .help("Refresh screens, windows and cameras")
        }
        .onChange(of: state.mode) { Task { await state.applySources() } }
        .onChange(of: state.selectedScreenID) { Task { await state.applySources() } }
        .onChange(of: state.selectedCameraID) { Task { await state.applySources() } }
    }

    @ViewBuilder private var recordButtons: some View {
        HStack(spacing: 6) {
            switch state.phase {
            case .starting, .idle:
                Button { state.record() } label: { Label("Record", systemImage: "record.circle") }
                    .buttonStyle(.borderedProminent).tint(.red)
                    .disabled(!state.canRecord || editor.exportProgress != nil)
                    .keyboardShortcut("r", modifiers: [.command, .shift])
            case .recording:
                Button { state.stop() } label: {
                    Label("Stop", systemImage: "stop.fill")
                        .foregroundStyle(.black)
                }
                .buttonStyle(.borderedProminent)
                .tint(.yellow)
                .keyboardShortcut("r", modifiers: [.command, .shift])
            case .paused:
                Button { state.resume() } label: { Label("Record", systemImage: "record.circle") }
                    .buttonStyle(.borderedProminent).tint(.red)
                    .disabled(editor.exportProgress != nil)
                    .keyboardShortcut("r", modifiers: [.command, .shift])
            }
            Button { state.discardLast() } label: { Label("Discard last", systemImage: "arrow.uturn.backward") }
                .disabled(!state.canDiscard || editor.exportProgress != nil)
                .help("Delete the clip being recorded, or the last recorded clip")
        }
    }

    private var exportButton: some View {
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
        .help("Save the finished video as MP4; the recorded clips are then deleted")
    }

    private var shortcutsButton: some View {
        Button {
            showsShortcuts.toggle()
        } label: {
            Image(systemName: "questionmark.circle")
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

private struct CaptureOptionsPopover: View {
    let state: AppState

    var body: some View {
        let recording = state.phase == .recording
        VStack(alignment: .leading, spacing: 10) {
            Text("Display Capture")
                .font(.headline)
            VStack(alignment: .leading, spacing: 8) {
                optionToggle("Hide Gild", keyPath: \.hideApp)
                optionToggle("Menu bar (crop when off)", keyPath: \.showMenuBar)
                optionToggle("Dock & ⌘Tab switcher", keyPath: \.showDockAndSwitcher)
                optionToggle("Notifications", keyPath: \.showNotifications)
                optionToggle("Control Center & Spotlight", keyPath: \.showControlCenterAndSpotlight)
                optionToggle("Mouse cursor", keyPath: \.showCursor)
            }
            .disabled(recording)
            if recording {
                Text("Stop recording to change capture visibility.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(width: 250)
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
    private let rows: [(key: String, label: String)] = [
        ("Space", "Play / Pause"),
        ("S", "Split"),
        ("Q / [", "Trim Start"),
        ("W / ]", "Trim End"),
        ("← / →", "Step frame"),
        ("J / K / L", "Jump ±2s / Pause"),
        ("T", "Transcript"),
        ("C", "Captions"),
        ("V", "Video / Camera"),
        ("Shift + Click", "Select range"),
        ("⌘ + Click", "Toggle clip"),
        ("⌘A", "Select all"),
        ("Delete", "Delete clips"),
        ("⌘Z", "Undo"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Keyboard Shortcuts")
                .font(.headline)
            VStack(spacing: 5) {
                ForEach(rows, id: \.key) { row in
                    HStack(spacing: 12) {
                        Text(row.label)
                            .font(.callout)
                            .foregroundStyle(.primary)
                        Spacer()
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
        .padding(14)
        .frame(width: 240)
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
                Label("Screen recording ready", systemImage: "display")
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

            if hasClips, editor.state.phase != .recording {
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
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 8)

            HStack(spacing: 4) {
                transportIconButton(
                    title: "Trim Start",
                    systemImage: "arrow.right.to.line",
                    help: "Trim start to playhead (Q)",
                    disabled: !editor.canTrimAtPlayhead
                ) { editor.trimAtPlayhead(keepAfter: true) }

                transportIconButton(
                    title: "Trim End",
                    systemImage: "arrow.left.to.line",
                    help: "Trim end to playhead (W)",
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
