import SwiftUI

/// The single window: recording controls on top, the preview in the middle,
/// the timeline at the bottom and the inspector on the right.
struct MainView: View {
    let editor: Editor

    var body: some View {
        VStack(spacing: 0) {
            TopBar(editor: editor, state: editor.state)
            Divider()
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    PreviewArea(editor: editor)
                        .padding([.horizontal, .top], 16)
                    TransportBar(editor: editor)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                    ClipTimeline(editor: editor)
                        .padding([.horizontal, .bottom], 16)
                }
                Divider()
                Inspector(editor: editor)
                    .frame(width: 300)
            }
        }
        .frame(minWidth: 1100, minHeight: 720)
        .onAppear { editor.installKeyboardShortcuts() }
    }
}

// MARK: Top bar

private struct TopBar: View {
    let editor: Editor
    @Bindable var state: AppState

    var body: some View {
        HStack(spacing: 12) {
            sources
            Spacer(minLength: 8)
            MicMeter(state: state)
            ElapsedTime(state: state)
                .frame(minWidth: 44, alignment: .trailing)
            recordButtons
            Divider().frame(height: 22)
            exportButton
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .controlSize(.large)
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
            Picker(selection: $state.selectedScreenID) {
                ForEach(state.screenChoices) { Text($0.title).tag(Optional($0.id)) }
            } label: {
                Image(systemName: "display")
            }
            .frame(maxWidth: 210)
            .disabled(!state.mode.capturesScreen)
            .help("Screen or window to record")
            Picker(selection: $state.selectedCameraID) {
                ForEach(state.cameras, id: \.uniqueID) { Text($0.localizedName).tag(Optional($0.uniqueID)) }
            } label: {
                Image(systemName: "video")
            }
            .frame(maxWidth: 190)
            .disabled(!state.mode.capturesCamera)
            .help("Camera")
            Button {
                Task { await state.refreshSources() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .help("Refresh screens, windows and cameras")
        }
        .disabled(locked)
        .onChange(of: state.mode) { Task { await state.applySources() } }
        .onChange(of: state.selectedScreenID) { Task { await state.applySources() } }
        .onChange(of: state.selectedCameraID) { Task { await state.applySources() } }
    }

    @ViewBuilder private var recordButtons: some View {
        HStack(spacing: 8) {
            switch state.phase {
            case .starting, .idle:
                Button { state.record() } label: { Label("Record", systemImage: "record.circle") }
                    .buttonStyle(.borderedProminent).tint(.red)
                    .disabled(!state.canRecord || editor.exportProgress != nil)
                    .keyboardShortcut("r", modifiers: [.command, .shift])
            case .recording:
                Button { state.pause() } label: { Label("Pause", systemImage: "pause.fill") }
                    .buttonStyle(.borderedProminent).tint(.orange)
                    .keyboardShortcut("r", modifiers: [.command, .shift])
            case .paused:
                Button { state.resume() } label: { Label("Resume", systemImage: "record.circle") }
                    .buttonStyle(.borderedProminent).tint(.red)
                    .keyboardShortcut("r", modifiers: [.command, .shift])
            }
            if state.canStop {
                Button { state.stop() } label: { Label("Stop", systemImage: "stop.fill") }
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
                    ProgressView(value: progress).frame(width: 60)
                    Text("\(Int(progress * 100)) %").monospacedDigit()
                }
            } else {
                Label("Export", systemImage: "square.and.arrow.up")
            }
        }
        .buttonStyle(.borderedProminent)
        .disabled(!editor.canExport)
        .help("Save the finished video as MP4; the recorded clips are then deleted")
    }
}

/// Recorded time of the project; ticks only while recording.
private struct ElapsedTime: View {
    let state: AppState

    var body: some View {
        if state.phase == .recording {
            SwiftUI.TimelineView(.periodic(from: .now, by: 0.5)) { context in
                HStack(spacing: 6) {
                    Circle().fill(.red).frame(width: 8, height: 8)
                    label(state.recordedSeconds(at: context.date))
                }
            }
        } else {
            label(state.recordedSeconds(at: .now)).foregroundStyle(.secondary)
        }
    }

    private func label(_ seconds: Double) -> some View {
        Text(formatTime(seconds)).monospacedDigit()
    }
}

private struct MicMeter: View {
    let state: AppState

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: state.isMicSilent ? "mic.slash" : "mic")
                .foregroundStyle(state.isMicSilent ? .orange : .secondary)
            LevelMeter(state: state).frame(width: 64, height: 6)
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

    var body: some View {
        let state = editor.state
        ZStack {
            Color.black
            if editor.showsProject {
                PlayerView(player: editor.player.player)
            } else if state.mode.capturesCamera {
                CameraPreview(session: state.engine.cameraSession)
            } else {
                Label("Screen only", systemImage: "display").foregroundStyle(.secondary)
            }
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
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Play button, playhead time, the camera/video switch and the edit buttons.
private struct TransportBar: View {
    let editor: Editor

    var body: some View {
        let player = editor.player
        let hasClips = !(editor.project?.editedClips.isEmpty ?? true)
        HStack(spacing: 10) {
            Button { player.togglePlay() } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill").frame(width: 18)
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
                .help("Preview the edited video or the live camera")
            }
            if let message = editor.state.message ?? player.error {
                Text(message).font(.callout).foregroundStyle(.orange).lineLimit(2)
            }
            Spacer()
            Button { editor.splitAtPlayhead() } label: { Label("Split", systemImage: "scissors") }
                .help("Split the clip at the playhead (S)")
                .disabled(!editor.canEdit || !hasClips)
            Button { editor.deleteSelected() } label: { Label("Delete", systemImage: "trash") }
                .help("Delete the selected clip (Delete)")
                .disabled(!editor.canEdit || editor.selectedClipID == nil)
            Button { editor.undo() } label: { Label("Undo", systemImage: "arrow.uturn.backward") }
                .help("Undo the last edit (⌘Z)")
                .disabled(!editor.canEdit || !editor.canUndo)
        }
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
