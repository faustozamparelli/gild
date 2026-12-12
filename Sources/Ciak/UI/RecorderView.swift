import SwiftUI

/// Minimal recorder window: sources, camera preview, controls, mic meter and
/// the project's clips.
struct RecorderView: View {
    @Bindable var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            sourcePickers
            ZStack {
                Rectangle().fill(.black)
                if state.mode.capturesCamera {
                    CameraPreview(session: state.engine.cameraSession)
                } else {
                    Text("Screen only").foregroundStyle(.secondary)
                }
            }
            .frame(width: 480, height: 270)
            .clipShape(RoundedRectangle(cornerRadius: 8))

            controls
            MicMeter(state: state)
            ClipStrip(project: state.project)
            if let message = state.message {
                Text(message).font(.callout).foregroundStyle(.orange)
            }
        }
        .padding(16)
        .frame(width: 512)
    }

    private var sourcePickers: some View {
        let locked = state.phase == .recording || state.phase == .starting
        return VStack(alignment: .leading, spacing: 8) {
            Picker("Mode", selection: $state.mode) {
                ForEach(RecordingMode.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            HStack {
                Picker("Screen", selection: $state.selectedScreenID) {
                    ForEach(state.screenChoices) { Text($0.title).tag(Optional($0.id)) }
                }
                .disabled(!state.mode.capturesScreen)
                Button {
                    Task { await state.refreshSources() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("Refresh screens, windows and cameras")
            }
            Picker("Camera", selection: $state.selectedCameraID) {
                ForEach(state.cameras, id: \.uniqueID) { Text($0.localizedName).tag(Optional($0.uniqueID)) }
            }
            .disabled(!state.mode.capturesCamera)
        }
        .disabled(locked)
        .onChange(of: state.mode) { Task { await state.applySources() } }
        .onChange(of: state.selectedScreenID) { Task { await state.applySources() } }
        .onChange(of: state.selectedCameraID) { Task { await state.applySources() } }
    }

    private var controls: some View {
        HStack {
            Button("Record") { state.record() }.disabled(!state.canRecord)
                .keyboardShortcut("r", modifiers: [.command, .shift])
            Button("Pause") { state.pause() }.disabled(!state.canPause)
            Button("Resume") { state.resume() }.disabled(!state.canResume)
            Button("Discard last") { state.discardLast() }.disabled(!state.canDiscard)
            Button("Stop") { state.stop() }.disabled(!state.canStop)
            Spacer()
            ElapsedTime(state: state)
        }
        .overlay(alignment: .bottomTrailing) {
            if state.phase == .idle, state.project != nil {
                Button("New project") { state.newProject() }.offset(y: 28)
                    .buttonStyle(.link)
            }
        }
    }
}

/// Recorded time of the project; ticks only while recording.
private struct ElapsedTime: View {
    let state: AppState

    var body: some View {
        if state.phase == .recording {
            TimelineView(.periodic(from: .now, by: 0.5)) { context in
                HStack(spacing: 6) {
                    Circle().fill(.red).frame(width: 8, height: 8)
                    label(state.recordedSeconds(at: context.date))
                }
            }
        } else {
            label(state.recordedSeconds(at: .now))
        }
    }

    private func label(_ seconds: Double) -> some View {
        let whole = Int(seconds)
        return Text(String(format: "%d:%02d", whole / 60, whole % 60)).monospacedDigit()
    }
}

private struct MicMeter: View {
    let state: AppState

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "mic")
            LevelMeter(state: state).frame(height: 6)
            if state.isMicSilent {
                Text("Mic silent").font(.caption).foregroundStyle(.orange)
            }
        }
    }
}

/// The project's clips, in order, updating as clips finish.
private struct ClipStrip: View {
    let project: Project?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(project?.name ?? "No project").font(.headline)
            ScrollView(.horizontal) {
                HStack {
                    ForEach(Array((project?.clips ?? []).enumerated()), id: \.element.id) { index, clip in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("#\(index + 1)").bold()
                            Text(clip.mode.title).font(.caption)
                            Text(clip.status == .complete ? String(format: "%.1f s", clip.duration) : "recording…")
                                .font(.caption).monospacedDigit()
                        }
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary))
                    }
                }
            }
            .frame(height: 70)
        }
    }
}
