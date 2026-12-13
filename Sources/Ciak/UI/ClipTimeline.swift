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
            let layout = TimelineLayout(clips: clips, width: geometry.size.width - reserved)
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(theme.timelineTrough)
                    .overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(theme.border, lineWidth: 1)
                    }
                    .frame(height: Self.height)
                if clips.isEmpty, pending.isEmpty {
                    Text("Recorded clips appear here. Each stop ends a clip.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .frame(height: Self.height)
                }
                ForEach(layout.items) { item in
                    ClipTile(
                        item: item,
                        selected: editor.selectedClipIDs.contains(item.id),
                        theme: theme,
                        thumbnails: editor.thumbnails,
                        url: project.map { editor.state.store.clipURL(item.clip, in: $0) }
                    )
                    .frame(width: item.width, height: Self.height)
                    .offset(x: item.x)
                }
                ForEach(Array(pending.enumerated()), id: \.element.id) { index, clip in
                    PendingTile(recording: editor.state.phase == .recording && clip.id == pending.last?.id)
                        .frame(width: 100, height: Self.height)
                        .offset(x: layout.contentWidth + (layout.items.isEmpty ? 0 : TimelineLayout.gap) + CGFloat(index) * 104)
                }
                if !layout.items.isEmpty {
                    Playhead(player: editor.player, layout: layout)
                        .frame(width: max(1, layout.contentWidth), height: Self.height)
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                guard !layout.items.isEmpty else { return }
                let distance = hypot(value.translation.width, value.translation.height)
                if distance >= 3 || isScrubbing {
                    isScrubbing = true
                    let clampedX = min(max(value.location.x, 0), layout.contentWidth)
                    editor.player.seek(to: layout.time(at: clampedX))
                }
            }.onEnded { value in
                let wasScrubbing = isScrubbing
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
        .frame(height: Self.height + 12)
    }
}

private struct ClipTile: View {
    let item: TimelineLayout.Item
    let selected: Bool
    let theme: Theme
    let thumbnails: Thumbnails
    let url: URL?

    var body: some View {
        let clip = item.clip
        let count = max(1, Int((item.width / 96).rounded(.up)))
        ZStack(alignment: .bottomLeading) {
            HStack(spacing: 0) {
                ForEach(0..<count, id: \.self) { index in
                    let offset = item.duration * (Double(index) + 0.5) / Double(count)
                    Group {
                        if let url, let image = thumbnails.image(for: url, at: clip.sourceTime(atEditedOffset: offset)) {
                            Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fill)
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

            let autoZoomOverride = clip.tracks.contains(.screen) ? clip.autoZoomOverride : nil

            // Top-right badge pills for layout, auto-zoom, and speed overrides
            if clip.speed != 1 || clip.layoutOverride != nil || autoZoomOverride != nil {
                HStack(spacing: 3) {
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
                HStack(spacing: 4) {
                    Text("\(item.number)").bold()
                    Text(formatDuration(item.duration))
                    if !clip.cuts.isEmpty { Image(systemName: "scissors") }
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
                .strokeBorder(selected ? Color.accentColor : theme.border, lineWidth: selected ? 2 : 1)
        }
        .help("Clip \(item.number): \(clip.mode.title), \(formatDuration(item.duration))")
    }

    private func layoutSymbol(for layout: ClipLayout) -> String {
        switch layout {
        case .face: "person.fill"
        case .faceFramed: "person.crop.rectangle"
        case .screen: "display"
        case .screenWithFace: "person.crop.circle"
        case .screenWithCard: "rectangle.inset.bottomright.filled"
        case .sideBySide: "rectangle.split.2x1"
        case .sideBySideReversed: "rectangle.split.2x1.fill"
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
                Label(recording ? "Recording" : "Saving", systemImage: recording ? "record.circle" : "hourglass")
                    .font(.caption)
                    .foregroundStyle(recording ? .red : .secondary)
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

    func makeNSView(context: Context) -> PlayheadView {
        let view = PlayheadView()
        view.timeline = layout
        view.player = player
        view.listener = player.addTimeListener { [weak view] time in view?.show(time) }
        return view
    }

    func updateNSView(_ view: PlayheadView, context: Context) {
        view.timeline = layout
        view.show(player.time)
    }

    static func dismantleNSView(_ view: PlayheadView, coordinator: ()) {
        if let id = view.listener { MainActor.assumeIsolated { view.player?.removeTimeListener(id) } }
    }

    final class PlayheadView: NSView {
        var timeline: TimelineLayout?
        var listener: UUID?
        weak var player: PreviewPlayer?
        private let line = CALayer()
        private let knob = CALayer()

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            for part in [line, knob] {
                part.shadowRadius = 1.5
                part.shadowOffset = .zero
                layer?.addSublayer(part)
            }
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

        private func updateAppearance() {
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let fill = isDark ? NSColor.white.cgColor : NSColor(white: 0.1, alpha: 1).cgColor
            let shadow = isDark ? NSColor.black.cgColor : NSColor.white.withAlphaComponent(0.75).cgColor
            let shadowOpacity: Float = isDark ? 0.65 : 0.6
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for part in [line, knob] {
                part.backgroundColor = fill
                part.shadowColor = shadow
                part.shadowOpacity = shadowOpacity
            }
            CATransaction.commit()
        }

        func show(_ time: Double) {
            guard let timeline else { return }
            let x = timeline.x(for: time)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            line.frame = CGRect(x: x - 1, y: 0, width: 2, height: bounds.height)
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
