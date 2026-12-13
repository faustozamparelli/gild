import SwiftUI

/// Right column: the selected clip(s) layout and speed, the project's look,
/// audio levels, export options, and below them the collapsible transcript.
struct Inspector: View {
    let editor: Editor
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let theme = Theme(colorScheme: colorScheme)
        VStack(spacing: 0) {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    if !editor.selectedClips.isEmpty {
                        ClipSection(editor: editor, theme: theme)
                        sectionDivider(theme)
                    }
                    LookSection(editor: editor, theme: theme)
                    sectionDivider(theme)
                    AudioSection(editor: editor)
                    sectionDivider(theme)
                    ExportSection(editor: editor)
                }
                .padding(.vertical, 6)
            }
            .scrollIndicators(.never)

            if editor.showsTranscript {
                Rectangle().fill(theme.divider).frame(height: 1)
                TranscriptSlot(editor: editor)
                    .frame(height: 270)
            }
        }
        .background(theme.canvas)
    }

    private func sectionDivider(_ theme: Theme) -> some View {
        Rectangle()
            .fill(theme.divider)
            .frame(height: 1)
            .padding(.horizontal, 16)
    }
}

extension Editor {
    func styleBinding<Value>(_ key: WritableKeyPath<VideoStyle, Value>) -> Binding<Value> {
        Binding(get: { self.style[keyPath: key] }, set: { value in self.editStyle { $0[keyPath: key] = value } })
    }
}

// MARK: Section chrome helpers

private struct SectionHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder let trailing: () -> Trailing

    init(_ title: String, @ViewBuilder trailing: @escaping () -> Trailing = { EmptyView() }) {
        self.title = title
        self.trailing = trailing
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title.uppercased())
                .font(.system(size: 11, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(.secondary)
            Spacer()
            trailing()
        }
    }
}

private struct InspectorRow<Content: View>: View {
    let label: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(.primary)
            Spacer(minLength: 6)
            content()
        }
    }
}

private struct OptionPillButton: View {
    let title: String
    let selected: Bool
    let theme: Theme
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: selected ? .semibold : .medium))
                .monospacedDigit()
                .foregroundStyle(selected ? Color.white : Color.primary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(selected ? Color.accentColor : theme.surface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(selected ? Color.clear : theme.border, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
    }
}

private struct SpeedPills: View {
    let activeSpeed: Double?
    let theme: Theme
    let onSelect: (Double) -> Void

    private let speeds: [Double] = [1, 1.25, 1.5, 2.0]

    var body: some View {
        HStack(spacing: 4) {
            ForEach(speeds, id: \.self) { speed in
                let selected = activeSpeed.map { abs($0 - speed) < 0.001 } ?? false
                OptionPillButton(title: speedTitle(speed), selected: selected, theme: theme) {
                    onSelect(speed)
                }
            }
        }
    }
}

private struct AutoZoomPills: View {
    let activeValue: Bool?
    let isMixed: Bool
    let theme: Theme
    let onSelect: (Bool?) -> Void

    private let options: [(title: String, value: Bool?)] = [
        ("Default", nil),
        ("On", true),
        ("Off", false)
    ]

    var body: some View {
        HStack(spacing: 4) {
            ForEach(options, id: \.title) { option in
                let selected = !isMixed && activeValue == option.value
                OptionPillButton(title: option.title, selected: selected, theme: theme) {
                    onSelect(option.value)
                }
            }
        }
    }
}

// MARK: Clip section

private struct ClipSection: View {
    let editor: Editor
    let theme: Theme

    private enum MultiLayoutTag: Hashable {
        case mixed
        case projectDefault
        case layout(ClipLayout)
    }

    var body: some View {
        let clips = editor.selectedClips
        VStack(alignment: .leading, spacing: 12) {
            if clips.count == 1, let clip = clips.first {
                singleClipBody(clip)
            } else if clips.count > 1 {
                multiClipBody(clips)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .disabled(!editor.canEdit)
    }

    @ViewBuilder
    private func singleClipBody(_ clip: Clip) -> some View {
        let number = (editor.project?.editedClips.firstIndex(where: { $0.id == clip.id }) ?? 0) + 1
        SectionHeader("Clip \(number)") {
            Text("\(formatDuration(clip.editedDuration)) of \(formatDuration(clip.duration))")
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }

        InspectorRow(label: "Layout") {
            Picker("Layout", selection: Binding(
                get: { clip.layoutOverride },
                set: { editor.setLayout($0, for: clip.id) }
            )) {
                Text("Project default").tag(ClipLayout?.none)
                ForEach(ClipLayout.allCases.filter { $0.resolved(hasScreen: clip.hasScreen, hasCamera: clip.hasCamera) == $0 }) {
                    Text($0.title).tag(Optional($0))
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .frame(maxWidth: 165)
        }

        if clip.tracks.contains(.screen) {
            InspectorRow(label: "Auto-zoom") {
                Picker("Auto-zoom", selection: Binding(
                    get: { clip.autoZoomOverride },
                    set: { editor.setAutoZoom($0, for: clip.id) }
                )) {
                    Text("Default").tag(Bool?.none)
                    Text("On").tag(Bool?.some(true))
                    Text("Off").tag(Bool?.some(false))
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
                .frame(maxWidth: 165)
            }
            .help("Turn auto-zoom on or off for this clip")
        }

        VStack(alignment: .leading, spacing: 6) {
            Text("Speed")
                .font(.system(size: 12))
                .foregroundStyle(.primary)
            SpeedPills(activeSpeed: clip.speed, theme: theme) { speed in
                editor.setSpeed(speed, for: clip.id)
            }
        }

        VStack(alignment: .leading, spacing: 6) {
            Text("Trim")
                .font(.system(size: 12))
                .foregroundStyle(.primary)
            HStack(spacing: 6) {
                Button("Start to playhead") {
                    editor.trimAtPlayhead(keepAfter: true)
                }
                .controlSize(.small)
                .frame(maxWidth: .infinity)
                .disabled(!editor.canTrimAtPlayhead)
                .help("Trim start (Q)")

                Button("End to playhead") {
                    editor.trimAtPlayhead(keepAfter: false)
                }
                .controlSize(.small)
                .frame(maxWidth: .infinity)
                .disabled(!editor.canTrimAtPlayhead)
                .help("Trim end (W)")
            }
        }
    }

    @ViewBuilder
    private func multiClipBody(_ clips: [Clip]) -> some View {
        let totalEdited = clips.reduce(0.0) { $0 + $1.editedDuration }
        let uniqueLayouts = Set(clips.map(\.layoutOverride))
        let layoutSelection: MultiLayoutTag = {
            if uniqueLayouts.count == 1, let common = uniqueLayouts.first {
                return common.map(MultiLayoutTag.layout) ?? .projectDefault
            }
            return .mixed
        }()
        let validLayouts = ClipLayout.allCases.filter { layout in
            clips.allSatisfy { layout.resolved(hasScreen: $0.hasScreen, hasCamera: $0.hasCamera) == layout }
        }
        let layoutChoices = validLayouts.isEmpty ? ClipLayout.allCases : validLayouts

        let commonSpeed: Double? = {
            guard let first = clips.first?.speed else { return nil }
            return clips.allSatisfy { abs($0.speed - first) < 0.001 } ? first : nil
        }()

        SectionHeader("\(clips.count) Clips Selected") {
            Button("Clear") {
                editor.clearSelection()
            }
            .buttonStyle(.plain)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(Color.accentColor)
        }

        InspectorRow(label: "Layout") {
            Picker("Layout", selection: Binding(
                get: { layoutSelection },
                set: { selection in
                    switch selection {
                    case .mixed: break
                    case .projectDefault: editor.setLayout(nil, for: editor.selectedClipIDs)
                    case .layout(let layout): editor.setLayout(layout, for: editor.selectedClipIDs)
                    }
                }
            )) {
                if layoutSelection == .mixed {
                    Text("Mixed").tag(MultiLayoutTag.mixed)
                }
                Text("Project default").tag(MultiLayoutTag.projectDefault)
                ForEach(layoutChoices) { layout in
                    Text(layout.title).tag(MultiLayoutTag.layout(layout))
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .frame(maxWidth: 165)
        }

        let screenClips = clips.filter { $0.tracks.contains(.screen) }
        if !screenClips.isEmpty {
            let uniqueAutoZoom = Set(screenClips.map(\.autoZoomOverride))
            let isMixed = uniqueAutoZoom.count > 1
            let commonAutoZoom: Bool? = isMixed ? nil : (uniqueAutoZoom.first ?? nil)

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Auto-zoom")
                        .font(.system(size: 12))
                        .foregroundStyle(.primary)
                    Spacer()
                    if isMixed {
                        Text("Mixed")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
                AutoZoomPills(activeValue: commonAutoZoom, isMixed: isMixed, theme: theme) { override in
                    editor.setAutoZoom(override, for: editor.selectedClipIDs)
                }
            }
            .help("Turn auto-zoom on or off for selected clips")
        }

        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Speed")
                    .font(.system(size: 12))
                    .foregroundStyle(.primary)
                Spacer()
                if commonSpeed == nil {
                    Text("Mixed")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            SpeedPills(activeSpeed: commonSpeed, theme: theme) { speed in
                editor.setSpeed(speed, for: editor.selectedClipIDs)
            }
        }

        InspectorRow(label: "Combined length") {
            Text("\(formatDuration(totalEdited)) total")
                .font(.system(size: 12))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: Look section

private struct LookSection: View {
    let editor: Editor
    let theme: Theme

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 3)

    var body: some View {
        let style = editor.style
        VStack(alignment: .leading, spacing: 14) {
            SectionHeader("Look")

            // 3-column visual layout grid for all 9 ClipLayouts
            LazyVGrid(columns: columns, spacing: 6) {
                ForEach(ClipLayout.allCases) { layout in
                    let selected = style.layout == layout
                    Button {
                        editor.editStyle { $0.layout = layout }
                    } label: {
                        VStack(spacing: 4) {
                            LayoutPreviewIcon(layout: layout, selected: selected, theme: theme)
                            Text(layout.title)
                                .font(.system(size: 10, weight: selected ? .semibold : .regular))
                                .foregroundStyle(selected ? Color.accentColor : Color.primary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                        .padding(.horizontal, 4)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(selected ? Color.accentColor.opacity(theme.isDark ? 0.16 : 0.10) : theme.surface)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(selected ? Color.accentColor : theme.border, lineWidth: selected ? 1.5 : 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .help(layout.title)
                }
            }

            // Background swatches + picture button
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Background")
                        .font(.system(size: 12))
                    Spacer()
                    HStack(spacing: 6) {
                        if style.backgroundImagePath != nil {
                            Button("Remove") { editor.editStyle { $0.backgroundImagePath = nil } }
                                .controlSize(.small)
                        }
                        Button("Picture…") { editor.chooseBackgroundImage() }
                            .controlSize(.small)
                    }
                }
                HStack(spacing: 7) {
                    ForEach(BackgroundPreset.all) { preset in
                        let selected = style.backgroundImagePath == nil && style.background == preset.id
                        Button {
                            editor.editStyle {
                                $0.background = preset.id
                                $0.backgroundImagePath = nil
                            }
                        } label: {
                            Circle()
                                .fill(LinearGradient(
                                    colors: [color(preset.from), color(preset.to)],
                                    startPoint: .topLeading, endPoint: .bottomTrailing
                                ))
                                .frame(width: 20, height: 20)
                                .overlay(
                                    Circle().strokeBorder(theme.border, lineWidth: 1)
                                )
                                .overlay(
                                    Circle()
                                        .strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 2)
                                        .padding(-2)
                                )
                        }
                        .buttonStyle(.plain)
                        .help(preset.title)
                    }
                    Spacer(minLength: 0)
                }
            }

            // Sliders
            VStack(spacing: 10) {
                sliderRow("Padding", value: editor.styleBinding(\.padding), range: 0...200, readout: "\(Int(style.padding)) px")
                sliderRow("Corners", value: editor.styleBinding(\.cornerRadius), range: 0...60, readout: "\(Int(style.cornerRadius)) px")
                sliderRow("Camera size", value: editor.styleBinding(\.bubbleSize), range: 0.15...0.5, readout: "\(Int((style.bubbleSize * 100).rounded()))%")
            }

            // Toggles
            VStack(spacing: 8) {
                InspectorRow(label: "Shadow") {
                    Toggle("Shadow", isOn: editor.styleBinding(\.shadow))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                InspectorRow(label: "Flip camera") {
                    Toggle("Flip camera", isOn: editor.styleBinding(\.mirrorCamera))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                InspectorRow(label: "Captions") {
                    Toggle("Captions", isOn: editor.styleBinding(\.captionsEnabled))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                InspectorRow(label: "Auto-zoom") {
                    Toggle("Auto-zoom", isOn: editor.styleBinding(\.autoZoomEnabled))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                .help("Automatically zoom and pan screen recordings around clicks")

                if style.autoZoomEnabled {
                    InspectorRow(label: "Zoom") {
                        Picker("Zoom", selection: editor.styleBinding(\.autoZoomStrength)) {
                            ForEach(AutoZoomStrength.allCases) { strength in
                                Text(strength.title).tag(strength)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .controlSize(.small)
                        .frame(maxWidth: 165)
                    }
                    InspectorRow(label: "Motion") {
                        Picker("Motion", selection: editor.styleBinding(\.autoZoomBehavior)) {
                            ForEach(AutoZoomBehavior.allCases) { behavior in
                                Text(behavior.title).tag(behavior)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .controlSize(.small)
                        .frame(maxWidth: 165)
                    }
                    .help("Steady locks calmly onto clicks (best when moving the mouse a lot). Follow gently tracks the cursor and pulls back on rapid movement.")
                }
            }

            // Camera corner
            InspectorRow(label: "Camera corner") {
                Picker("Camera corner", selection: editor.styleBinding(\.bubbleCorner)) {
                    Image(systemName: "arrow.up.left").tag(BubbleCorner.topLeft)
                    Image(systemName: "arrow.up.right").tag(BubbleCorner.topRight)
                    Image(systemName: "arrow.down.left").tag(BubbleCorner.bottomLeft)
                    Image(systemName: "arrow.down.right").tag(BubbleCorner.bottomRight)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
                .frame(width: 132)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    private func sliderRow(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, readout: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title)
                    .font(.system(size: 12))
                Spacer()
                Text(readout)
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: range)
                .controlSize(.small)
        }
    }

    private func color(_ c: [Double]) -> Color { Color(red: c[0], green: c[1], blue: c[2]) }
}

/// Crisp miniature 16:9 vector diagram for each `ClipLayout`.
private struct LayoutPreviewIcon: View {
    let layout: ClipLayout
    let selected: Bool
    let theme: Theme

    var body: some View {
        let screenFill = selected
            ? Color.accentColor.opacity(theme.isDark ? 0.34 : 0.24)
            : (theme.isDark ? Color.white.opacity(0.18) : Color.black.opacity(0.12))
        let cameraFill = selected
            ? Color.accentColor.opacity(theme.isDark ? 0.85 : 0.78)
            : (theme.isDark ? Color.white.opacity(0.55) : Color.black.opacity(0.42))
        let frameFill = theme.isDark ? Color.white.opacity(0.05) : Color.black.opacity(0.04)

        ZStack {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(frameFill)
            GeometryReader { geo in
                let w = geo.size.width
                let h = geo.size.height
                switch layout {
                case .face:
                    cameraTile(fill: cameraFill, iconSize: 10)
                        .frame(width: w, height: h)
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))

                case .faceFramed:
                    cameraTile(fill: cameraFill, iconSize: 9)
                        .frame(width: w - 8, height: h - 6)
                        .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                        .position(x: w / 2, y: h / 2)

                case .screen:
                    screenTile(fill: screenFill)
                        .frame(width: w, height: h)
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))

                case .screenWithFace:
                    screenTile(fill: screenFill)
                        .frame(width: w - 6, height: h - 6)
                        .clipShape(RoundedRectangle(cornerRadius: 2.5, style: .continuous))
                        .position(x: w / 2, y: h / 2)
                    Circle()
                        .fill(cameraFill)
                        .frame(width: 11, height: 11)
                        .overlay(Circle().stroke(theme.canvas, lineWidth: 1))
                        .position(x: w - 8, y: h - 8)

                case .screenWithCard:
                    screenTile(fill: screenFill)
                        .frame(width: w - 6, height: h - 6)
                        .clipShape(RoundedRectangle(cornerRadius: 2.5, style: .continuous))
                        .position(x: w / 2, y: h / 2)
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(cameraFill)
                        .frame(width: 15, height: 10)
                        .overlay(RoundedRectangle(cornerRadius: 2, style: .continuous).stroke(theme.canvas, lineWidth: 1))
                        .position(x: w - 10, y: h - 8)

                case .sideBySide:
                    HStack(spacing: 2) {
                        screenTile(fill: screenFill)
                            .frame(width: (w - 8) * 0.64, height: h - 6)
                            .clipShape(RoundedRectangle(cornerRadius: 2, style: .continuous))
                        cameraTile(fill: cameraFill, iconSize: 7)
                            .frame(width: (w - 8) * 0.36, height: h - 6)
                            .clipShape(RoundedRectangle(cornerRadius: 2, style: .continuous))
                    }
                    .position(x: w / 2, y: h / 2)

                case .sideBySideReversed:
                    HStack(spacing: 2) {
                        cameraTile(fill: cameraFill, iconSize: 7)
                            .frame(width: (w - 8) * 0.36, height: h - 6)
                            .clipShape(RoundedRectangle(cornerRadius: 2, style: .continuous))
                        screenTile(fill: screenFill)
                            .frame(width: (w - 8) * 0.64, height: h - 6)
                            .clipShape(RoundedRectangle(cornerRadius: 2, style: .continuous))
                    }
                    .position(x: w / 2, y: h / 2)

                case .splitFiftyFifty:
                    HStack(spacing: 2) {
                        screenTile(fill: screenFill)
                            .frame(width: (w - 8) * 0.5, height: h - 6)
                            .clipShape(RoundedRectangle(cornerRadius: 2, style: .continuous))
                        cameraTile(fill: cameraFill, iconSize: 7)
                            .frame(width: (w - 8) * 0.5, height: h - 6)
                            .clipShape(RoundedRectangle(cornerRadius: 2, style: .continuous))
                    }
                    .position(x: w / 2, y: h / 2)

                case .faceWithScreen:
                    cameraTile(fill: cameraFill.opacity(0.65), iconSize: 9)
                        .frame(width: w, height: h)
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(selected ? Color.white : (theme.isDark ? Color.white.opacity(0.85) : Color.black.opacity(0.72)))
                        .frame(width: 17, height: 11)
                        .overlay(RoundedRectangle(cornerRadius: 2, style: .continuous).stroke(theme.canvas, lineWidth: 1))
                        .position(x: w - 11, y: h - 8.5)
                }
            }
        }
        .frame(width: 52, height: 30)
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(selected ? Color.accentColor.opacity(0.5) : theme.border, lineWidth: 0.75)
        )
    }

    private func screenTile(fill: Color) -> some View {
        Rectangle().fill(fill)
    }

    private func cameraTile(fill: Color, iconSize: CGFloat) -> some View {
        ZStack {
            Rectangle().fill(fill)
            Image(systemName: "person.fill")
                .font(.system(size: iconSize))
                .foregroundStyle(theme.isDark ? Color.black.opacity(0.65) : Color.white.opacity(0.9))
        }
    }
}

// MARK: Audio & Export sections

private struct AudioSection: View {
    let editor: Editor

    var body: some View {
        let style = editor.style
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader("Audio")
            volumeSlider("Microphone", value: editor.styleBinding(\.microphoneVolume), level: style.microphoneVolume)
            volumeSlider("Mac audio", value: editor.styleBinding(\.systemVolume), level: style.systemVolume)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    private func volumeSlider(_ title: String, value: Binding<Double>, level: Double) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title).font(.system(size: 12))
                Spacer()
                Text("\(Int((level * 100).rounded()))%")
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: 0...2)
                .controlSize(.small)
        }
    }
}

private struct ExportSection: View {
    let editor: Editor

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader("Export")
            InspectorRow(label: "HEVC (smaller file)") {
                Toggle("HEVC (smaller file)", isOn: Binding(
                    get: { editor.exportsHEVC },
                    set: { editor.exportsHEVC = $0 }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }
}
