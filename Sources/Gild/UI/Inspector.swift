import AppKit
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
                    } else {
                        NewClipsSection(editor: editor, theme: theme)
                            .disabled(editor.exportProgress != nil)
                        sectionDivider(theme)
                    }
                    if editor.showsProject {
                        TextSection(editor: editor, theme: theme)
                            .disabled(editor.exportProgress != nil || !editor.canEdit)
                        sectionDivider(theme)
                    }
                    LookSection(editor: editor, theme: theme)
                        .disabled(editor.exportProgress != nil)
                    sectionDivider(theme)
                    AudioSection(editor: editor)
                        .disabled(editor.exportProgress != nil)
                    sectionDivider(theme)
                    ExportSection(editor: editor)
                        .disabled(editor.exportProgress != nil)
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

    @ViewState private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: selected ? .semibold : .medium))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .foregroundStyle(selected ? Color.white : Color.primary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5)
                .padding(.horizontal, 2)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(selected ? Color.accentColor : (isHovered ? theme.surfaceHover : theme.surface))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(selected ? Color.clear : theme.border, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

private struct SpeedPills: View {
    let activeSpeed: Double?
    let theme: Theme
    let onSelect: (Double) -> Void

    static let presets: [Double] = [1, 1.1, 1.2, 1.35, 1.5, 1.75]

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Self.presets, id: \.self) { speed in
                let selected = activeSpeed.map { abs($0 - speed) < 0.001 } ?? false
                OptionPillButton(title: speedTitle(speed), selected: selected, theme: theme) {
                    onSelect(speed)
                }
            }
        }
    }
}

private struct DefaultSpeedToggleRow: View {
    let targetSpeed: Double?
    let editor: Editor

    var body: some View {
        let currentDefault = editor.style.defaultSpeed
        if let targetSpeed {
            let isDefault = abs(currentDefault - targetSpeed) < 0.001
            let isBaseline = abs(targetSpeed - 1.0) < 0.001 && isDefault
            HStack(spacing: 6) {
                Toggle(isOn: Binding(
                    get: { isDefault && !isBaseline },
                    set: { enabled in
                        editor.editStyle { style in
                            style.defaultSpeed = enabled ? targetSpeed : 1.0
                        }
                    }
                )) {
                    Text(isBaseline
                         ? "Future clips default to 1×"
                         : (isDefault
                            ? "Default for future clips"
                            : (abs(currentDefault - 1.0) > 0.001
                               ? "Use for future clips (default \(speedTitle(currentDefault)))"
                               : "Use for future clips")))
                        .font(.system(size: 11))
                        .foregroundStyle(isDefault && !isBaseline ? .primary : .secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .toggleStyle(.checkbox)
                .controlSize(.small)
                .disabled(isBaseline)
                Spacer(minLength: 0)
            }
            .help("Apply \(speedTitle(targetSpeed)) automatically to newly recorded clips")
        } else if abs(currentDefault - 1.0) > 0.001 {
            Text("Future clips default to \(speedTitle(currentDefault))")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
    }
}

private struct NewClipsSection: View {
    let editor: Editor
    let theme: Theme

    var body: some View {
        let defaultSpeed = editor.style.defaultSpeed
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader("New Clips") {
                Text("Default \(speedTitle(defaultSpeed))")
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            SpeedPills(activeSpeed: defaultSpeed, theme: theme) { speed in
                editor.editStyle { $0.defaultSpeed = speed }
            }
            .help("Speed applied automatically to newly recorded clips")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }
}

private struct AutoZoomPills: View {
    let activeValue: Bool?
    let isMixed: Bool
    let theme: Theme
    let onSelect: (Bool?) -> Void

    private let options: [(title: String, value: Bool?)] = [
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

        if clip.tracks.contains(.screen) {
            InspectorRow(label: "Auto-zoom") {
                Picker("Auto-zoom", selection: Binding(
                    get: { editor.autoZoomIsOn(clip) },
                    set: { editor.setAutoZoom(on: $0, for: [clip.id]) }
                )) {
                    Text("On").tag(true)
                    Text("Off").tag(false)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
                .frame(maxWidth: 110)
            }
            .help("Zoom in on clicks in this clip")
        }

        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Speed")
                    .font(.system(size: 12))
                    .foregroundStyle(.primary)
                Spacer()
                if !SpeedPills.presets.contains(where: { abs($0 - clip.speed) < 0.001 }) {
                    Text(speedTitle(clip.speed))
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            SpeedPills(activeSpeed: clip.speed, theme: theme) { speed in
                editor.setSpeed(speed, for: clip.id)
            }
            DefaultSpeedToggleRow(targetSpeed: clip.speed, editor: editor)
        }
    }

    @ViewBuilder
    private func multiClipBody(_ clips: [Clip]) -> some View {
        let totalEdited = clips.reduce(0.0) { $0 + $1.editedDuration }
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

        let screenClips = clips.filter { $0.tracks.contains(.screen) }
        if !screenClips.isEmpty {
            let uniqueAutoZoom = Set(screenClips.map { editor.autoZoomIsOn($0) })
            let isMixed = uniqueAutoZoom.count > 1
            let commonAutoZoom: Bool? = isMixed ? nil : uniqueAutoZoom.first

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
                AutoZoomPills(activeValue: commonAutoZoom, isMixed: isMixed, theme: theme) { value in
                    editor.setAutoZoom(on: value ?? true, for: Set(screenClips.map(\.id)))
                }
            }
            .help("Zoom in on clicks in the selected clips")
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
            DefaultSpeedToggleRow(targetSpeed: commonSpeed, editor: editor)
        }

        InspectorRow(label: "Combined length") {
            Text("\(formatDuration(totalEdited)) total")
                .font(.system(size: 12))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: Text section

/// Words over the video: a list of the project's texts, and the selected
/// one's wording, look, size, place and timing.
private struct TextSection: View {
    let editor: Editor
    let theme: Theme

    private static let spots: [(x: Double, y: Double)] = [
        (0.2, 0.15), (0.5, 0.15), (0.8, 0.15),
        (0.2, 0.5), (0.5, 0.5), (0.8, 0.5),
        (0.2, 0.85), (0.5, 0.85), (0.8, 0.85),
    ]

    var body: some View {
        let placed = editor.placedTexts
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader("Text") {
                Button {
                    editor.addText()
                } label: {
                    Label("Add", systemImage: "plus")
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .help("Add text at the playhead (⌘T)")
            }
            if placed.isEmpty {
                Text("Add words over the video at the playhead (⌘T). They stay with their clip when you trim or move it.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(spacing: 2) {
                    ForEach(placed) { item in
                        let selected = editor.selectedTextID == item.id
                        Button {
                            if selected { editor.selectedTextID = nil } else { editor.selectText(item.id) }
                        } label: {
                            HStack(spacing: 8) {
                                Text(formatTime(item.start))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                Text(item.text.text.isEmpty ? "Empty text" : item.text.text.replacingOccurrences(of: "\n", with: " "))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Spacer(minLength: 0)
                            }
                            .font(.system(size: 12))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(selected ? Color.accentColor.opacity(theme.isDark ? 0.18 : 0.12) : .clear,
                                        in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(selected ? "Stop editing this text" : "Edit this text and jump to it")
                    }
                }
            }
            if let text = editor.selectedText {
                details(text)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    @ViewBuilder
    private func details(_ text: ClipText) -> some View {
        let id = text.id
        let speed = editor.project?.clips.first { $0.texts.contains { $0.id == id } }?.speed ?? 1
        VStack(alignment: .leading, spacing: 10) {
            TextField("Text", text: Binding(
                get: { text.text },
                set: { value in editor.updateText(id, continuous: true) { $0.text = value } }
            ), axis: .vertical)
            .lineLimit(1...4)
            .textFieldStyle(.roundedBorder)

            Picker("Look", selection: Binding(
                get: { text.look },
                set: { value in editor.updateText(id) { $0.look = value } }
            )) {
                ForEach(ClipText.Look.allCases) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.small)

            slider("Size", value: text.size, range: ClipText.sizeRange, readout: "\(Int(text.size)) px") { value in
                editor.updateText(id, continuous: true) { $0.size = value.rounded() }
            }

            let duration = (text.end - text.start) / speed
            slider("Duration", value: min(30, duration), range: 0.5...30, readout: String(format: "%.1f s", duration)) { value in
                editor.updateText(id, continuous: true) { $0.end = $0.start + (value * 10).rounded() / 10 * speed }
            }

            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Place")
                        .font(.system(size: 12))
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(22), spacing: 3), count: 3), spacing: 3) {
                        ForEach(Self.spots.indices, id: \.self) { index in
                            let spot = Self.spots[index]
                            let selected = abs(text.x - spot.x) < 0.02 && abs(text.y - spot.y) < 0.02
                            Button {
                                editor.updateText(id) { $0.x = spot.x; $0.y = spot.y }
                            } label: {
                                RoundedRectangle(cornerRadius: 3, style: .continuous)
                                    .fill(selected ? Color.accentColor : theme.surface)
                                    .overlay(RoundedRectangle(cornerRadius: 3, style: .continuous).strokeBorder(theme.border))
                                    .frame(width: 22, height: 14)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                Text("Or drag the text in the preview while it shows.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Button("Start at Playhead") { editor.moveTextToPlayhead(id) }
                    .help("Move this text so it starts where the playhead is (on the same clip)")
                Spacer()
                Button("Delete", role: .destructive) { editor.deleteText(id) }
                    .help("Remove this text (⌘Z brings it back)")
            }
            .controlSize(.small)
        }
        .padding(10)
        .background(theme.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func slider(_ title: String, value: Double, range: ClosedRange<Double>, readout: String,
                        set: @escaping (Double) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title).font(.system(size: 12))
                Spacer()
                Text(readout).font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
            }
            Slider(value: Binding(get: { value }, set: set), in: range)
                .controlSize(.small)
        }
    }
}

// MARK: Look section

private struct LookSection: View {
    let editor: Editor
    let theme: Theme

    @ViewState private var hoveredLayout: ClipLayout?
    @ViewState private var hoveredBackgroundID: String?
    @ViewState private var showUnlockSheet = false
    @ViewState private var showLicensePopover = false

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 3)
    private let swatchColumns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 8)

    var body: some View {
        let style = editor.style
        // With clips selected, the layout grid shows and sets their layout;
        // everything else in Look stays project-wide.
        let selectedClips = editor.selectedClips
        let clipLayouts = Set(selectedClips.map {
            ($0.layoutOverride ?? style.layout).resolved(hasScreen: $0.hasScreen, hasCamera: $0.hasCamera)
        })
        let shownLayout: ClipLayout? = selectedClips.isEmpty ? style.layout : (clipLayouts.count == 1 ? clipLayouts.first : nil)
        let activeLayout = shownLayout ?? style.layout
        let showsBackdropControls = activeLayout != .face && activeLayout != .faceWithScreen
        let showsShadowControl = activeLayout != .face
        let showsCameraControls = activeLayout.usesCamera
        let showsFloatingControls = activeLayout.hasFloatingOverlay
        let showsAutoZoomControls = activeLayout.usesScreen
        let showsSwapControl = style.layout.supportsSwap
            || editor.state.project?.clips.contains { $0.layoutOverride?.supportsSwap == true } == true

        VStack(alignment: .leading, spacing: 14) {
            SectionHeader("Look") {
                Button("Reset") { editor.resetLook() }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .disabled(style == style.withDefaultLook)
                    .help("Put layout, background, padding, corners, shadow and camera settings back to Gild's defaults (for this project and new recordings)")
            }

            HStack(spacing: 6) {
                Text(selectedClips.isEmpty
                     ? "Layout of the whole project"
                     : selectedClips.count == 1 ? "Layout of the selected clip" : "Layout of the \(selectedClips.count) selected clips")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                if selectedClips.contains(where: { $0.layoutOverride != nil }) {
                    Button("Use project layout") {
                        editor.setLayout(nil, for: editor.selectedClipIDs)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .help("Make the selected clips follow the project's layout (\(style.layout.title)) again")
                }
            }

            // 3-column visual layout grid for all ClipLayouts
            LazyVGrid(columns: columns, spacing: 6) {
                ForEach(ClipLayout.allCases) { layout in
                    let selected = shownLayout == layout
                    let hovered = hoveredLayout == layout
                    // A layout needs sources the clip recorded (no face layout for a screen-only clip).
                    let possible = selectedClips.isEmpty || selectedClips.contains {
                        layout.resolved(hasScreen: $0.hasScreen, hasCamera: $0.hasCamera) == layout
                    }
                    Button {
                        if selectedClips.isEmpty {
                            editor.editStyle { $0.layout = layout }
                        } else {
                            editor.setLayout(layout, for: editor.selectedClipIDs)
                        }
                    } label: {
                        VStack(spacing: 4) {
                            LayoutPreviewIcon(layout: layout, selected: selected, theme: theme, swapSides: style.swapSides)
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
                                .fill(selected
                                    ? Color.accentColor.opacity(theme.isDark ? 0.16 : 0.10)
                                    : (hovered ? theme.surfaceHover : theme.surface))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(selected ? Color.accentColor : theme.border, lineWidth: selected ? 1.5 : 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(!possible)
                    .opacity(possible ? 1 : 0.4)
                    .help(possible
                          ? (selectedClips.isEmpty ? "\(layout.title) for the whole project" : "\(layout.title) for the selected clip(s) only")
                          : "\(layout.title) needs a source these clips didn't record")
                    .onHover { isHovering in
                        hoveredLayout = isHovering ? layout : (hoveredLayout == layout ? nil : hoveredLayout)
                    }
                }
            }

            if showsBackdropControls {
                // Background swatches + picture button
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Background")
                            .font(.system(size: 12))
                        Spacer()
                        HStack(spacing: 6) {
                            if style.backgroundImagePath != nil {
                                Button("Remove") { editor.removeBackgroundImage() }
                                    .controlSize(.small)
                            }
                            Button("Picture…") { editor.chooseBackgroundImage() }
                                .controlSize(.small)
                        }
                    }
                    LazyVGrid(columns: swatchColumns, spacing: 6) {
                        ForEach(BackgroundPreset.all) { preset in
                            let selected = style.backgroundImagePath == nil && style.background == preset.id
                            let hovered = hoveredBackgroundID == preset.id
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
                                    .frame(width: 22, height: 22)
                                    .overlay(
                                        Circle().strokeBorder(Color.primary.opacity(0.22), lineWidth: 1)
                                    )
                                    .overlay(
                                        Circle()
                                            .strokeBorder(
                                                selected ? Color.accentColor : (hovered ? Color.primary.opacity(0.45) : .clear),
                                                lineWidth: selected ? 2 : 1.5
                                            )
                                            .padding(-2.5)
                                    )
                                    .padding(2.5)
                            }
                            .buttonStyle(.plain)
                            .help(preset.title)
                            .onHover { isHovering in
                                hoveredBackgroundID = isHovering ? preset.id : (hoveredBackgroundID == preset.id ? nil : hoveredBackgroundID)
                            }
                        }
                    }
                }
            }

            // Sliders
            if showsBackdropControls || showsFloatingControls {
                VStack(spacing: 10) {
                    if showsBackdropControls {
                        sliderRow("Padding", value: editor.styleBinding(\.padding), range: 0...200, readout: "\(Int(style.padding)) px")
                        sliderRow("Corners", value: editor.styleBinding(\.cornerRadius), range: 0...60, readout: "\(Int(style.cornerRadius)) px")
                    }
                    if showsFloatingControls {
                        let sizeLabel = style.layout == .faceWithScreen ? "Screen PiP size" : "Camera size"
                        sliderRow(sizeLabel, value: editor.styleBinding(\.bubbleSize), range: 0.15...0.5, readout: "\(Int((style.bubbleSize * 100).rounded()))%")
                        let marginLabel = style.layout == .faceWithScreen ? "Screen PiP padding" : "Camera padding"
                        sliderRow(marginLabel, value: editor.styleBinding(\.cameraMargin), range: 0...200, readout: "\(Int(style.cameraMargin)) px")
                    }
                }
            }

            // Toggles
            VStack(spacing: 8) {
                if showsShadowControl {
                    InspectorRow(label: "Shadow") {
                        Toggle("Shadow", isOn: editor.styleBinding(\.shadow))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                }
                if showsCameraControls {
                    InspectorRow(label: "Flip camera") {
                        Toggle("Flip camera", isOn: editor.styleBinding(\.mirrorCamera))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                }
                if showsSwapControl {
                    InspectorRow(label: "Swap sides") {
                        Toggle("Swap sides", isOn: editor.styleBinding(\.swapSides))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                }
                if showsAutoZoomControls {
                    InspectorRow(label: "Auto-zoom") {
                        Toggle("Auto-zoom", isOn: editor.styleBinding(\.autoZoomEnabled))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                    .help("Automatically zoom and pan screen recordings around clicks")

                    if style.autoZoomEnabled
                        || editor.state.project?.clips.contains(where: { $0.autoZoomOverride == true }) == true {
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
            }

            // Floating overlay corner
            if showsFloatingControls {
                let cornerLabel = style.layout == .faceWithScreen ? "Screen PiP corner" : "Camera corner"
                InspectorRow(label: cornerLabel) {
                    Picker(cornerLabel, selection: editor.styleBinding(\.bubbleCorner)) {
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

            // Corner watermark (locked ON until €5 license is activated)
            let license = WatermarkLicense.shared
            let watermarkVisible = !license.isUnlocked || style.watermarkEnabled
            VStack(spacing: 8) {
                InspectorRow(label: "Watermark") {
                    if license.isUnlocked {
                        HStack(spacing: 6) {
                            Button {
                                showLicensePopover = true
                            } label: {
                                Image(systemName: "checkmark.seal.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("License active — click to manage")
                            .popover(isPresented: $showLicensePopover, arrowEdge: .bottom) {
                                WatermarkLicensePopover(license: license, editor: editor) {
                                    showLicensePopover = false
                                }
                            }

                            Toggle("Watermark", isOn: editor.styleBinding(\.watermarkEnabled))
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.small)
                        }
                    } else {
                        Button {
                            license.errorMessage = nil
                            showUnlockSheet = true
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "lock.fill")
                                    .font(.system(size: 9, weight: .semibold))
                                Text("Remove · €5")
                                    .font(.system(size: 11, weight: .medium))
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                Capsule()
                                    .fill(Color.accentColor.opacity(theme.isDark ? 0.22 : 0.14))
                            )
                            .foregroundStyle(Color.accentColor)
                        }
                        .buttonStyle(.plain)
                        .help("Watermark is on. One-time €5 license unlocks turning it off.")
                    }
                }

                if watermarkVisible {
                    InspectorRow(label: "Watermark corner") {
                        Picker("Watermark corner", selection: editor.styleBinding(\.watermarkCorner)) {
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
                    sliderRow(
                        "Watermark margin",
                        value: editor.styleBinding(\.watermarkMargin),
                        range: 0...120,
                        readout: "\(Int(style.watermarkMargin)) px"
                    )
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .sheet(isPresented: $showUnlockSheet) {
            WatermarkUnlockSheet(license: WatermarkLicense.shared, editor: editor) {
                showUnlockSheet = false
            }
        }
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

private struct WatermarkLicensePopover: View {
    let license: WatermarkLicense
    let editor: Editor
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.seal.fill")
                    .foregroundStyle(.green)
                Text("Watermark unlock active")
                    .font(.system(size: 12, weight: .semibold))
            }
            if let stored = license.stored {
                Text("Key: \(stored.displayKey)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            if let error = license.errorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                if license.isValidating {
                    ProgressView()
                        .controlSize(.small)
                }
                Spacer()
                Button("Deactivate on this Mac", role: .destructive) {
                    Task {
                        if await license.deactivate() {
                            editor.refreshPreview()
                            onClose()
                        }
                    }
                }
                .controlSize(.small)
                .disabled(license.isValidating)
            }
        }
        .padding(12)
        .frame(width: 240)
        .onAppear { license.errorMessage = nil }
    }
}

private struct WatermarkUnlockSheet: View {
    let license: WatermarkLicense
    let editor: Editor
    let onDismiss: () -> Void

    @ViewState private var keyInput = ""

    private static let previewImage: NSImage? = {
        let candidates: [URL?] = [
            Bundle.main.url(forResource: "Watermark", withExtension: "png"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("Resources/Watermark.png"),
        ]
        for case let url? in candidates {
            if let image = NSImage(contentsOf: url) { return image }
        }
        return nil
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                if let img = Self.previewImage {
                    Image(nsImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(height: 36)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Remove the Gild watermark")
                        .font(.headline)
                    Text("One-time €5 purchase · yours forever")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            Text("Gild is free to use with a small corner watermark. Pay €5 once via Polar to unlock turning the watermark off on your recordings (works offline after activation).")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let checkoutURL = WatermarkLicense.Config.checkoutURL {
                Button {
                    NSWorkspace.shared.open(checkoutURL)
                } label: {
                    HStack {
                        Spacer()
                        Image(systemName: "arrow.up.right.square")
                        Text("Get License Key — €5")
                            .fontWeight(.semibold)
                        Spacer()
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            } else {
                Text("Checkout is not configured in this build.")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("Already have a license key?")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    TextField("Paste license key…", text: $keyInput)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                        .disabled(license.isValidating)
                        .onSubmit { submitKey() }
                    Button {
                        submitKey()
                    } label: {
                        if license.isValidating {
                            ProgressView()
                                .controlSize(.small)
                                .frame(width: 56)
                        } else {
                            Text("Activate")
                                .frame(minWidth: 56)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(license.isValidating || keyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if let error = license.errorMessage {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack {
                Spacer()
                Button("Close") { onDismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(license.isValidating)
            }
        }
        .padding(20)
        .frame(width: 390)
        .interactiveDismissDisabled(license.isValidating)
    }

    private func submitKey() {
        let trimmed = keyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !license.isValidating else { return }
        Task {
            let ok = await license.activate(key: trimmed)
            if ok {
                editor.editStyle { $0.watermarkEnabled = false }
                editor.refreshPreview()
                onDismiss()
            }
        }
    }
}

/// Crisp miniature 16:9 vector diagram for each `ClipLayout`.
private struct LayoutPreviewIcon: View {
    let layout: ClipLayout
    let selected: Bool
    let theme: Theme
    var swapSides = false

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
                    .environment(\.layoutDirection, swapSides ? .rightToLeft : .leftToRight)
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
                    .environment(\.layoutDirection, swapSides ? .rightToLeft : .leftToRight)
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

/// With clips selected: turn their microphone / Mac audio off or on, for
/// those clips only. With none selected: the project's levels, each with an
/// on/off switch that keeps the slider where it was.
private struct AudioSection: View {
    let editor: Editor

    var body: some View {
        let selected = editor.selectedClips
        VStack(alignment: .leading, spacing: 10) {
            if selected.isEmpty {
                SectionHeader("Audio")
                projectRow("Microphone", volume: \.microphoneVolume, muted: \.microphoneMuted)
                projectRow("Mac audio", volume: \.systemVolume, muted: \.systemMuted)
            } else {
                SectionHeader(selected.count == 1 ? "Audio — this clip" : "Audio — \(selected.count) clips")
                let ids = Set(selected.map(\.id))
                let withMic = selected.filter { $0.tracks.contains(.microphone) }
                let withSystem = selected.filter { $0.tracks.contains(.systemAudio) }
                if !withMic.isEmpty {
                    clipRow("Microphone", isOn: withMic.contains { !$0.microphoneMuted }) {
                        editor.setMuted(microphone: !$0, for: ids)
                    }
                }
                if !withSystem.isEmpty {
                    clipRow("Mac audio", isOn: withSystem.contains { !$0.systemAudioMuted }) {
                        editor.setMuted(systemAudio: !$0, for: ids)
                    }
                }
                Text("Applies to the selected \(selected.count == 1 ? "clip" : "clips") only. Clear the selection (Esc) for the project's levels.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    private func clipRow(_ title: String, isOn: Bool, set: @escaping (Bool) -> Void) -> some View {
        InspectorRow(label: title) {
            Toggle(title, isOn: Binding(get: { isOn }, set: set))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
        .help("Turn \(title.lowercased()) on or off for the selected clips")
    }

    private func projectRow(_ title: String, volume: WritableKeyPath<VideoStyle, Double>,
                            muted: WritableKeyPath<VideoStyle, Bool>) -> some View {
        let style = editor.style
        let isOn = !style[keyPath: muted]
        return VStack(alignment: .leading, spacing: 3) {
            HStack {
                Toggle(title, isOn: Binding(
                    get: { isOn },
                    set: { on in editor.editStyle { $0[keyPath: muted] = !on } }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .help("Turn \(title.lowercased()) on or off for the whole project")
                Text(title).font(.system(size: 12))
                Spacer()
                Text(isOn ? "\(Int((style[keyPath: volume] * 100).rounded()))%" : "Off")
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Slider(value: editor.styleBinding(volume), in: 0...2)
                .controlSize(.small)
                .disabled(!isOn)
        }
    }
}

private struct ExportSection: View {
    let editor: Editor

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader("Export")
            InspectorRow(label: "Size") {
                Picker("Size", selection: Binding(
                    get: { editor.exports4K },
                    set: { editor.exports4K = $0 }
                )) {
                    Text("1080p").tag(false)
                    Text("4K").tag(true)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
                .frame(maxWidth: 120)
            }
            .help("4K keeps screen text as sharp as it was recorded, and YouTube streams 4K uploads at a higher quality even to 1080p viewers. 1080p makes a smaller file.")
            InspectorRow(label: "HEVC (smaller file)") {
                Toggle("HEVC (smaller file)", isOn: Binding(
                    get: { editor.exportsHEVC },
                    set: { editor.exportsHEVC = $0 }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
            }
            InspectorRow(label: "Export .srt subtitles") {
                Toggle("Export .srt subtitles", isOn: Binding(
                    get: { editor.exportSRT },
                    set: { editor.exportSRT = $0 }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
            }
            .help("Save a matching .srt subtitle file alongside the exported MP4")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }
}
