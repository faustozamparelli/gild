import AppKit
import SwiftUI

/// Pure white / pure black macOS system theme tokens.
struct Theme {
    let colorScheme: ColorScheme

    var isDark: Bool { colorScheme == .dark }
    var canvas: Color { isDark ? Color.black : Color.white }
    var surface: Color { isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.035) }
    var surfaceHover: Color { isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.06) }
    var border: Color { isDark ? Color.white.opacity(0.12) : Color.black.opacity(0.10) }
    var divider: Color { isDark ? Color.white.opacity(0.09) : Color.black.opacity(0.08) }
    var previewBorder: Color { isDark ? Color.white.opacity(0.15) : Color.black.opacity(0.12) }
    var timelineTrough: Color { isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.045) }
}

/// Configures the hosting `NSWindow` for borderless full-size chrome while
/// preserving its window title (`"Gild"`) for automation and SelfTest lookup.
struct WindowChromeConfigurator: NSViewRepresentable {
    let colorScheme: ColorScheme

    func makeNSView(context: Context) -> ChromeView {
        ChromeView(colorScheme: colorScheme)
    }

    func updateNSView(_ view: ChromeView, context: Context) {
        view.colorScheme = colorScheme
        view.apply()
    }

    final class ChromeView: NSView {
        var colorScheme: ColorScheme

        init(colorScheme: ColorScheme) {
            self.colorScheme = colorScheme
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { fatalError("not used") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
        }

        func apply() {
            guard let window else { return }
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.styleMask.insert(.fullSizeContentView)
            window.isMovableByWindowBackground = false
            for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                window.standardWindowButton(button)?.isHidden = true
            }
            window.backgroundColor = colorScheme == .dark ? .black : .white
        }
    }
}

/// Transparent hit-target placed behind the top bar so dragging empty top-bar
/// space moves the borderless window without interfering with timeline scrubs
/// or inspector sliders.
struct WindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ view: DragView, context: Context) {}

    final class DragView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }

        override func mouseDown(with event: NSEvent) {
            window?.performDrag(with: event)
        }
    }
}
