import AppKit
import QuartzCore
import SwiftUI

/// Where each clip sits in the timeline. Widths follow edited duration,
/// with a minimum so short clips stay clickable; positions map to edited
/// time clip by clip, so the minimum never shifts the playhead.
struct TimelineLayout {
    struct Item: Identifiable {
        var clip: Clip
        var number: Int
        var start: Double
        var duration: Double
        var x: CGFloat
        var width: CGFloat

        var id: UUID { clip.id }
    }

    static let gap: CGFloat = 3
    static let minimumWidth: CGFloat = 36

    var items: [Item] = []
    var contentWidth: CGFloat = 0

    init(clips: [Clip], width: CGFloat) {
        let total = clips.reduce(0) { $0 + $1.editedDuration }
        guard total > 0 else { return }
        let perSecond = max(0, width - Self.gap * CGFloat(clips.count - 1)) / total
        var x: CGFloat = 0
        var start = 0.0
        for (index, clip) in clips.enumerated() {
            let w = max(Self.minimumWidth, (CGFloat(clip.editedDuration) * perSecond).rounded(.down))
            items.append(Item(clip: clip, number: index + 1, start: start, duration: clip.editedDuration, x: x, width: w))
            x += w + Self.gap
            start += clip.editedDuration
        }
        contentWidth = x - Self.gap
    }

    func x(for time: Double) -> CGFloat {
        guard let item = items.last(where: { $0.start <= time }) ?? items.first else { return 0 }
        let fraction = item.duration > 0 ? min(1, max(0, (time - item.start) / item.duration)) : 0
        return item.x + item.width * CGFloat(fraction)
    }

    func item(at x: CGFloat) -> Item? {
        items.first { x < $0.x + $0.width + Self.gap / 2 } ?? items.last
    }

    func time(at x: CGFloat) -> Double {
        guard let item = item(at: x) else { return 0 }
        let fraction = min(1, max(0, (x - item.x) / item.width))
        return item.start + item.duration * Double(fraction)
    }
}

/// The edited clips end to end with thumbnails; click a clip to select it
/// (Shift/⌘ for multi-select), drag to scrub without wiping selection. Clips
/// being recorded or saved show as placeholders at the end.
struct ClipTimeline: View {
    let editor: Editor
    static let height: CGFloat = 74

    @Environment(\.colorScheme) private var colorScheme
    @ViewState private var isScrubbing = false

    var body: some View {
        let theme = Theme(colorScheme: colorScheme)
        let project = editor.project
        let clips = project?.editedClips ?? []
        let pending = (project?.clips ?? []).filter { $0.status == .recording }
        GeometryReader { geometry in
            let reserved: CGFloat = pending.isEmpty ? 0 : CGFloat(pending.count) * 104
            let layout = TimelineLayout(clips: clips, width: max(0, geometry.size.width - reserved))
            let pendingStartX = layout.contentWidth + (layout.items.isEmpty ? 0 : TimelineLayout.gap)
            let pendingTotalWidth: CGFloat = pending.isEmpty
                ? 0
                : (layout.items.isEmpty ? 0 : TimelineLayout.gap) + CGFloat(pending.count) * 104 - 4
            let canvasWidth = max(geometry.size.width, layout.contentWidth + pendingTotalWidth)
            ScrollView(.horizontal, showsIndicators: false) {
                ZStack(alignment: .topLeading) {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(theme.timelineTrough)
                        .overlay {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(theme.border, lineWidth: 1)
                        }
                        .frame(width: canvasWidth, height: Self.height)
                    if clips.isEmpty, pending.isEmpty {
                        Text("Recorded clips appear here. Each stop ends a clip.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(width: canvasWidth, height: Self.height)
                    }
                    ForEach(layout.items) { item in
                        ClipTile(
                            item: item,
                            totalCount: layout.items.count,
                            selected: editor.selectedClipIDs.contains(item.id),
                            canEdit: editor.canEdit,
                            mirrorCamera: editor.style.mirrorCamera,
                            projectLayout: editor.style.layout,
                            projectAutoZoom: editor.style.autoZoomEnabled,
                            theme: theme,
                            thumbnails: editor.thumbnails,
                            url: project.map { editor.state.store.clipURL(item.clip, in: $0) },
                            onMoveClip: { droppedID, targetIndex in
                                editor.moveClip(id: droppedID, toEditedIndex: targetIndex)
                            },
                            onDeleteClip: {
                                if editor.selectedClipIDs.contains(item.id) {
                                    editor.deleteSelected()
                                } else {
                                    editor.edit { $0.removeAll { $0.id == item.id } }
                                }
                            }
                        )
                        .frame(width: item.width, height: Self.height)
                        .offset(x: item.x)
                    }
                    ForEach(Array(pending.enumerated()), id: \.element.id) { index, clip in
                        PendingTile(recording: editor.state.phase == .recording && clip.id == pending.last?.id)
                            .frame(width: 100, height: Self.height)
                            .offset(x: pendingStartX + CGFloat(index) * 104)
                    }
                    if !layout.items.isEmpty {
                        Playhead(player: editor.player, layout: layout, colorScheme: colorScheme)
                            .frame(width: max(1, layout.contentWidth), height: Self.height)
                    }
                }
                .frame(width: canvasWidth, height: Self.height, alignment: .topLeading)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard !layout.items.isEmpty else { return }
                        if !isScrubbing && hypot(value.translation.width, value.translation.height) >= 3 {
                            isScrubbing = true
                        }
                        if isScrubbing {
                            let clampedX = min(max(value.location.x, 0), layout.contentWidth)
                            editor.player.seek(to: layout.time(at: clampedX))
                        }
                    }.onEnded { value in
                        let wasScrubbing = isScrubbing || hypot(value.translation.width, value.translation.height) >= 3
                        isScrubbing = false
                        guard !wasScrubbing else { return }

                    let flags = NSEvent.modifierFlags
                    let shift = flags.contains(.shift)
                    let command = flags.contains(.command)

                    if !layout.items.isEmpty,
                       value.location.x <= layout.contentWidth + TimelineLayout.gap,
                       let item = layout.item(at: value.location.x) {
                        editor.selectClip(item.id, shift: shift, command: command)
                        if !shift && !command {
                            editor.player.seek(to: layout.time(at: value.location.x))
                        }
                    } else if !shift && !command {
                        editor.clearSelection()
                    }
                })
            }
            .scrollIndicators(.never)
        }
        .frame(height: Self.height + 12)
    }
}

private struct ClipTile: View {
    let item: TimelineLayout.Item
    let totalCount: Int
    let selected: Bool
    let canEdit: Bool
    let mirrorCamera: Bool
    let projectLayout: ClipLayout
    var projectAutoZoom = true
    let theme: Theme
    let thumbnails: Thumbnails
    let url: URL?
    let onMoveClip: (UUID, Int) -> Void
    let onDeleteClip: () -> Void

    @ViewState private var isHovered = false
    @ViewState private var isDropTargeted = false

    private var canReorder: Bool { canEdit && totalCount > 1 }
    /// The track the clip's layout mainly shows: the camera for face layouts
    /// (or a clip without screen), otherwise the screen.
    private var thumbnailRole: TrackRole {
        let clip = item.clip
        let layout = (clip.layoutOverride ?? projectLayout).resolved(hasScreen: clip.hasScreen, hasCamera: clip.hasCamera)
        let cameraFirst = layout == .face || layout == .faceFramed || layout == .faceWithScreen
        return clip.hasCamera && (cameraFirst || !clip.hasScreen) ? .camera : .screen
    }
    private var shouldMirrorThumbnail: Bool { thumbnailRole == .camera && mirrorCamera }

    var body: some View {
        let clip = item.clip
        let count = max(1, Int((item.width / 96).rounded(.up)))
        ZStack(alignment: .bottomLeading) {
            HStack(spacing: 0) {
                ForEach(0..<count, id: \.self) { index in
                    let offset = item.duration * (Double(index) + 0.5) / Double(count)
                    Group {
                        if let url, let image = thumbnails.image(for: url, role: thumbnailRole, at: clip.sourceTime(atEditedOffset: offset)) {
                            Image(decorative: image, scale: 1)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .scaleEffect(x: shouldMirrorThumbnail ? -1 : 1, y: 1)
                        } else {
                            Color.gray.opacity(0.35)
                        }
                    }
                    .frame(width: item.width / CGFloat(count), height: ClipTimeline.height)
                    .clipped()
                }
            }
            LinearGradient(colors: [.clear, .black.opacity(0.65)], startPoint: .center, endPoint: .bottom)

            if selected {
                Color.accentColor.opacity(0.12)
            }

            if isDropTargeted {
                Color.accentColor.opacity(0.18)
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(Color.accentColor)
                    .frame(width: 3, height: ClipTimeline.height - 8)
                    .padding(.leading, 2)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }

            // Shown only when the clip differs from the project's auto-zoom setting.
            let autoZoomOverride = clip.tracks.contains(.screen) && clip.autoZoomOverride != projectAutoZoom
                ? clip.autoZoomOverride : nil

            // Top-left reorder grip shown on hover when tile is wide enough to avoid overlapping top-right pills
            let showReorderGrip = isHovered && canReorder && item.width >= 72
            reorderGrip
                .opacity(showReorderGrip ? 1 : 0)
                .allowsHitTesting(showReorderGrip)
                .padding(4)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            // Top-right badge pills for layout, auto-zoom, and speed overrides
            let audioMuted = (clip.microphoneMuted && clip.tracks.contains(.microphone))
                || (clip.systemAudioMuted && clip.tracks.contains(.systemAudio))
            let hasText = !clip.textPieces().isEmpty
            if clip.speed != 1 || clip.layoutOverride != nil || autoZoomOverride != nil || audioMuted || hasText {
                HStack(spacing: 3) {
                    if hasText {
                        Image(systemName: "textformat")
                            .font(.system(size: 9, weight: .semibold))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 2)
                            .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }
                    if audioMuted {
                        Image(systemName: "speaker.slash.fill")
                            .font(.system(size: 9, weight: .semibold))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 2)
                            .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }
                    if let layout = clip.layoutOverride {
                        Image(systemName: layoutSymbol(for: layout))
                            .font(.system(size: 9, weight: .semibold))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 2)
                            .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }
                    if let zoomOverride = autoZoomOverride {
                        Image(systemName: zoomOverride ? "plus.magnifyingglass" : "minus.magnifyingglass")
                            .font(.system(size: 9, weight: .semibold))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 2)
                            .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }
                    if clip.speed != 1 {
                        Text(speedTitle(clip.speed))
                            .font(.system(size: 9.5, weight: .semibold))
                            .monospacedDigit()
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1.5)
                            .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }
                }
                .foregroundStyle(.white)
                .padding(4)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }

            if item.width > 56 {
                let hasInRangeCuts = clip.cuts.contains { $0.end > clip.trimIn + 0.01 && $0.start < clip.playEnd - 0.01 }
                HStack(spacing: 4) {
                    Text("\(item.number)").bold()
                    Text(formatDuration(item.duration))
                    if hasInRangeCuts { Image(systemName: "scissors") }
                }
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.white)
                .padding(5)
                .lineLimit(1)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(
                    (isDropTargeted || selected) ? Color.accentColor : theme.border,
                    lineWidth: (isDropTargeted || selected) ? 2 : 1
                )
        }
        .onHover { hovering in
            isHovered = hovering
        }
        .dropDestination(for: String.self) { items, _ in
            guard canReorder,
                  let raw = items.first,
                  let droppedID = UUID(uuidString: raw),
                  droppedID != item.id else { return false }
            onMoveClip(droppedID, item.number - 1)
            return true
        } isTargeted: { targeted in
            isDropTargeted = targeted && canReorder
        }
        .contextMenu {
            Button("Move Left (⌥←)") {
                onMoveClip(item.id, item.number - 2)
            }
            .disabled(!canEdit || item.number <= 1)

            Button("Move Right (⌥→)") {
                onMoveClip(item.id, item.number)
            }
            .disabled(!canEdit || item.number >= totalCount)

            Divider()

            Button("Delete", role: .destructive) {
                onDeleteClip()
            }
            .disabled(!canEdit)
        }
        .help("Clip \(item.number): \(clip.mode.title), \(formatDuration(item.duration))")
    }

    private var reorderGrip: some View {
        VStack(spacing: 1.5) {
            ForEach(0..<3, id: \.self) { _ in
                HStack(spacing: 1.5) {
                    Circle().frame(width: 2, height: 2)
                    Circle().frame(width: 2, height: 2)
                }
            }
        }
        .foregroundStyle(.white.opacity(0.92))
        .padding(.horizontal, 4)
        .padding(.vertical, 3)
        .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        .draggable(item.id.uuidString)
        .help("Drag to reorder clip")
    }

    private func layoutSymbol(for layout: ClipLayout) -> String {
        switch layout {
        case .face: "person.fill"
        case .faceFramed: "person.crop.rectangle"
        case .screen: "display"
        case .screenWithFace: "person.crop.circle"
        case .screenWithCard: "rectangle.inset.bottomright.filled"
        case .sideBySide: "rectangle.split.2x1"
        case .splitFiftyFifty: "square.split.2x1"
        case .faceWithScreen: "pip.fill"
        }
    }
}

private struct PendingTile: View {
    let recording: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(recording ? Color.red.opacity(0.22) : Color.gray.opacity(0.2))
            .overlay {
                if recording {
                    Label("Recording", systemImage: "record.circle")
                        .font(.caption)
                        .foregroundStyle(.red)
                } else {
                    HStack(spacing: 5) {
                        ProgressView().controlSize(.mini)
                        Text("Saving")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(recording ? Color.red.opacity(0.6) : .gray.opacity(0.4), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            }
    }
}

/// The playhead line, moved on a Core Animation layer by the player's time
/// listener, so playback never re-renders SwiftUI views. Clicks pass through.
private struct Playhead: NSViewRepresentable {
    let player: PreviewPlayer
    let layout: TimelineLayout
    let colorScheme: ColorScheme

    func makeNSView(context: Context) -> PlayheadView {
        let view = PlayheadView()
        view.timeline = layout
        view.player = player
        view.colorScheme = colorScheme
        view.updateAppearance()
        view.listener = player.addTimeListener { [weak view] time in view?.show(time) }
        return view
    }

    func updateNSView(_ view: PlayheadView, context: Context) {
        view.timeline = layout
        view.colorScheme = colorScheme
        view.updateAppearance()
        view.show(player.time)
    }

    static func dismantleNSView(_ view: PlayheadView, coordinator: ()) {
        if let id = view.listener { MainActor.assumeIsolated { view.player?.removeTimeListener(id) } }
    }

    final class PlayheadView: NSView {
        var timeline: TimelineLayout?
        var listener: UUID?
        var colorScheme: ColorScheme = .dark
        weak var player: PreviewPlayer?
        private let line = CALayer()
        private let knob = CALayer()

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            for part in [line, knob] {
                part.shadowOffset = .zero
                layer?.addSublayer(part)
            }
            line.cornerRadius = 1
            knob.cornerRadius = 5
            updateAppearance()
        }

        required init?(coder: NSCoder) { fatalError("not used") }

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            updateAppearance()
        }

        func updateAppearance() {
            let isDark = colorScheme == .dark
            let fill = isDark ? NSColor.white.cgColor : NSColor(white: 0.08, alpha: 1).cgColor
            let border = isDark ? NSColor.black.withAlphaComponent(0.8).cgColor : NSColor.white.withAlphaComponent(0.9).cgColor
            let borderWidth: CGFloat = isDark ? 1 : 0.75
            let shadow = isDark ? NSColor.black.cgColor : NSColor.white.withAlphaComponent(0.9).cgColor
            let shadowOpacity: Float = 0.85
            let shadowRadius: CGFloat = isDark ? 2.0 : 1.5
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for part in [line, knob] {
                part.backgroundColor = fill
                part.borderColor = border
                part.borderWidth = borderWidth
                part.shadowColor = shadow
                part.shadowOpacity = shadowOpacity
                part.shadowRadius = shadowRadius
            }
            CATransaction.commit()
        }

        func show(_ time: Double) {
            guard let timeline else { return }
            let x = timeline.x(for: time)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            line.frame = CGRect(x: x - 1.75, y: 0, width: 3.5, height: bounds.height)
            knob.frame = CGRect(x: x - 5, y: -4, width: 10, height: 10)
            CATransaction.commit()
        }

        override func layout() {
            super.layout()
            if let player { show(player.time) }
        }
    }
}

func formatDuration(_ seconds: Double) -> String {
    seconds < 60 ? String(format: "%.1f s", seconds) : formatTime(seconds)
}

func speedTitle(_ speed: Double) -> String {
    speed == speed.rounded() ? "\(Int(speed))×" : "\(String(format: "%g", speed))×"
}
