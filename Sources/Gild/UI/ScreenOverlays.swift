import AppKit
import SwiftUI

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}

/// A borderless, transparent panel above everything, on all Spaces, kept out
/// of screen captures where macOS allows it.
private class OverlayPanel: NSPanel {
    init(frame: NSRect, interactive: Bool) {
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        ignoresMouseEvents = !interactive
        isReleasedWhenClosed = false
        sharingType = .none
    }

    override var canBecomeKey: Bool { !ignoresMouseEvents }
}

// MARK: Area selection

/// Dims every screen and lets the user drag a rectangle on one of them.
/// Esc (or clicking without dragging) cancels.
@MainActor
final class AreaSelector {
    static let shared = AreaSelector()

    private var panels: [OverlayPanel] = []
    private var completion: ((CaptureArea?) -> Void)?

    func begin(completion: @escaping (CaptureArea?) -> Void) {
        guard panels.isEmpty else { return }
        self.completion = completion
        for screen in NSScreen.screens {
            guard let displayID = screen.displayID else { continue }
            let panel = OverlayPanel(frame: screen.frame, interactive: true)
            let view = AreaSelectionView(frame: CGRect(origin: .zero, size: screen.frame.size))
            view.onFinish = { [weak self] rect in
                self?.finish(rect.map { CaptureArea(displayID: displayID, rect: $0) })
            }
            panel.contentView = view
            panel.setFrame(screen.frame, display: false)
            panel.orderFrontRegardless()
            panels.append(panel)
        }
        // The panels take keyboard focus without activating Gild, so the app
        // being recorded stays in front. Focus goes to the screen under the
        // mouse, so Esc works at once.
        let mouse = NSEvent.mouseLocation
        let key = panels.first { $0.frame.contains(mouse) } ?? panels.first
        key?.makeKey()
        key.flatMap { $0.contentView }.map { key?.makeFirstResponder($0) }
        NSCursor.crosshair.push()
    }

    private func finish(_ area: CaptureArea?) {
        NSCursor.pop()
        panels.forEach { $0.orderOut(nil) }
        panels.removeAll()
        let completion = self.completion
        self.completion = nil
        completion?(area)
    }
}

private final class AreaSelectionView: NSView {
    var onFinish: ((CGRect?) -> Void)?
    private var start: CGPoint?
    private var selection: CGRect?

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onFinish?(nil) } else { super.keyDown(with: event) }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        window?.makeFirstResponder(self)
        start = convert(event.locationInWindow, from: nil)
        selection = nil
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start else { return }
        let p = convert(event.locationInWindow, from: nil)
        selection = CGRect(x: min(start.x, p.x), y: min(start.y, p.y),
                           width: abs(p.x - start.x), height: abs(p.y - start.y)).intersection(bounds)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        defer { start = nil }
        guard let selection = selection?.integral,
              selection.width >= CaptureArea.minimumSide, selection.height >= CaptureArea.minimumSide else {
            if selection == nil { onFinish?(nil) }  // a plain click cancels
            self.selection = nil
            needsDisplay = true
            return
        }
        // Flip to display-local top-left points (ScreenCaptureKit's sourceRect).
        onFinish?(CGRect(x: selection.minX, y: bounds.height - selection.maxY,
                         width: selection.width, height: selection.height))
    }

    override func draw(_ dirtyRect: NSRect) {
        let dim = NSBezierPath(rect: bounds)
        if let selection { dim.append(NSBezierPath(rect: selection)) }
        dim.windingRule = .evenOdd
        NSColor.black.withAlphaComponent(0.35).setFill()
        dim.fill()

        if let selection {
            NSColor.white.setStroke()
            let border = NSBezierPath(rect: selection.insetBy(dx: -0.5, dy: -0.5))
            border.lineWidth = 1
            border.stroke()
            drawLabel("\(Int(selection.width)) × \(Int(selection.height))",
                      at: CGPoint(x: selection.midX, y: max(selection.minY - 26, 8)))
        } else {
            drawLabel("Drag to select the area to record · Esc to cancel",
                      at: CGPoint(x: bounds.midX, y: bounds.midY))
        }
    }

    private func drawLabel(_ text: String, at center: CGPoint) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let size = (text as NSString).size(withAttributes: attributes)
        let box = CGRect(x: center.x - size.width / 2 - 10, y: center.y - size.height / 2 - 5,
                         width: size.width + 20, height: size.height + 10)
        NSColor.black.withAlphaComponent(0.7).setFill()
        NSBezierPath(roundedRect: box, xRadius: 7, yRadius: 7).fill()
        (text as NSString).draw(at: CGPoint(x: box.minX + 10, y: box.minY + 5), withAttributes: attributes)
    }
}

// MARK: Countdown

/// The big 3, 2, 1 shown in the middle of the recorded screen.
@MainActor
final class CountdownOverlay {
    static let shared = CountdownOverlay()

    private var panel: OverlayPanel?

    func show(_ number: Int, on screen: NSScreen?) {
        guard let screen = screen ?? NSScreen.main else { return }
        let side: CGFloat = 180
        let frame = CGRect(x: screen.frame.midX - side / 2, y: screen.frame.midY - side / 2, width: side, height: side)
        let panel = self.panel ?? OverlayPanel(frame: frame, interactive: false)
        panel.contentView = NSHostingView(rootView: CountdownBadge(number: number))
        panel.setFrame(frame, display: true)
        panel.orderFrontRegardless()
        self.panel = panel
    }

    func hide() {
        panel?.orderOut(nil)
    }
}

private struct CountdownBadge: View {
    let number: Int

    var body: some View {
        Text("\(number)")
            .font(.system(size: 96, weight: .bold, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 36, style: .continuous))
    }
}

// MARK: Area frame

/// A thin dashed frame drawn just outside the recorded area (so it never
/// appears in the recording) while counting down and recording.
@MainActor
final class AreaFrameOverlay {
    static let shared = AreaFrameOverlay()
    private static let outset: CGFloat = 4

    private var panel: OverlayPanel?

    /// `rect` is in display-local top-left points of `screen`.
    func show(_ rect: CGRect, on screen: NSScreen) {
        let global = CGRect(x: screen.frame.minX + rect.minX, y: screen.frame.maxY - rect.maxY,
                            width: rect.width, height: rect.height)
            .insetBy(dx: -Self.outset, dy: -Self.outset)
        let panel = self.panel ?? OverlayPanel(frame: global, interactive: false)
        if panel.contentView == nil { panel.contentView = AreaFrameView() }
        panel.setFrame(global, display: true)
        panel.orderFrontRegardless()
        self.panel = panel
    }

    func hide() {
        panel?.orderOut(nil)
    }
}

private final class AreaFrameView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(rect: bounds.insetBy(dx: 1, dy: 1))
        path.lineWidth = 2
        path.setLineDash([6, 4], count: 2, phase: 0)
        NSColor.systemRed.setStroke()
        path.stroke()
    }
}
