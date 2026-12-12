import SwiftUI

/// Right column: the selected clip's layout and speed, the project's look
/// and audio levels, and below them the transcript.
struct Inspector: View {
    let editor: Editor

    var body: some View {
        VStack(spacing: 0) {
            Form {
                ClipSection(editor: editor)
                StyleSection(editor: editor)
                Section("Audio") {
                    volumeSlider("Microphone", \.microphoneVolume)
                    volumeSlider("Mac audio", \.systemVolume)
                }
                Section("Export") {
                    Toggle("HEVC (smaller file)", isOn: Binding(get: { editor.exportsHEVC }, set: { editor.exportsHEVC = $0 }))
                }
            }
            .formStyle(.grouped)
            Divider()
            TranscriptSlot(editor: editor)
                .frame(height: 230)
        }
    }

    private func volumeSlider(_ title: String, _ key: WritableKeyPath<VideoStyle, Double>) -> some View {
        LabeledContent(title) {
            Slider(value: editor.styleBinding(key), in: 0...2)
        }
    }
}

extension Editor {
    func styleBinding<Value>(_ key: WritableKeyPath<VideoStyle, Value>) -> Binding<Value> {
        Binding(get: { self.style[keyPath: key] }, set: { value in self.editStyle { $0[keyPath: key] = value } })
    }
}

private struct ClipSection: View {
    let editor: Editor

    var body: some View {
        if let clip = editor.selectedClip, let number = editor.project?.editedClips.firstIndex(where: { $0.id == clip.id }) {
            Section("Clip \(number + 1)") {
                Picker("Layout", selection: Binding(get: { clip.layoutOverride }, set: { editor.setLayout($0, for: clip.id) })) {
                    Text("Project default").tag(ClipLayout?.none)
                    ForEach(ClipLayout.allCases.filter { $0.resolved(hasScreen: clip.hasScreen, hasCamera: clip.hasCamera) == $0 }) {
                        Text($0.title).tag(Optional($0))
                    }
                }
                Picker("Speed", selection: Binding(get: { clip.speed }, set: { editor.setSpeed($0, for: clip.id) })) {
                    ForEach([1, 1.25, 1.5, 2.0], id: \.self) { Text(speedTitle($0)).tag($0) }
                }
                .pickerStyle(.segmented)
                LabeledContent("Trim") {
                    HStack(spacing: 6) {
                        Button("Start to playhead") { editor.trimAtPlayhead(keepAfter: true) }
                        Button("End to playhead") { editor.trimAtPlayhead(keepAfter: false) }
                    }
                    .controlSize(.small)
                }
                LabeledContent("Length") {
                    Text("\(formatDuration(clip.editedDuration)) of \(formatDuration(clip.duration)) recorded")
                        .monospacedDigit()
                }
            }
            .disabled(!editor.canEdit)
        } else {
            Section("Clip") {
                Text("Select a clip in the timeline to change its layout, speed or trim.")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct StyleSection: View {
    let editor: Editor

    var body: some View {
        let style = editor.style
        Section("Look") {
            Picker("Layout", selection: editor.styleBinding(\.layout)) {
                ForEach(ClipLayout.allCases) { Text($0.title).tag($0) }
            }
            LabeledContent("Background") {
                HStack(spacing: 5) {
                    ForEach(BackgroundPreset.all) { preset in
                        let selected = style.backgroundImagePath == nil && style.background == preset.id
                        Button {
                            editor.editStyle {
                                $0.background = preset.id
                                $0.backgroundImagePath = nil
                            }
                        } label: {
                            Circle()
                                .fill(LinearGradient(colors: [color(preset.from), color(preset.to)],
                                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                                .frame(width: 16, height: 16)
                                .overlay(Circle().strokeBorder(selected ? Color.accentColor : .gray.opacity(0.4),
                                                               lineWidth: selected ? 2 : 0.5))
                        }
                        .buttonStyle(.plain)
                        .help(preset.title)
                    }
                }
            }
            LabeledContent("Picture") {
                HStack {
                    if style.backgroundImagePath != nil {
                        Button("Remove") { editor.editStyle { $0.backgroundImagePath = nil } }
                    }
                    Button("Choose…") { editor.chooseBackgroundImage() }
                }
                .controlSize(.small)
            }
            LabeledContent("Padding") { Slider(value: editor.styleBinding(\.padding), in: 0...200) }
            LabeledContent("Corners") { Slider(value: editor.styleBinding(\.cornerRadius), in: 0...60) }
            Toggle("Shadow", isOn: editor.styleBinding(\.shadow))
            Picker("Camera corner", selection: editor.styleBinding(\.bubbleCorner)) {
                Image(systemName: "arrow.up.left").tag(BubbleCorner.topLeft)
                Image(systemName: "arrow.up.right").tag(BubbleCorner.topRight)
                Image(systemName: "arrow.down.left").tag(BubbleCorner.bottomLeft)
                Image(systemName: "arrow.down.right").tag(BubbleCorner.bottomRight)
            }
            .pickerStyle(.segmented)
            LabeledContent("Camera size") { Slider(value: editor.styleBinding(\.bubbleSize), in: 0.15...0.5) }
        }
    }

    private func color(_ c: [Double]) -> Color { Color(red: c[0], green: c[1], blue: c[2]) }
}
