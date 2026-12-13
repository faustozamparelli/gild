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
        private weak var observedWindow: NSWindow?
        private var observers: [NSObjectProtocol] = []

        init(colorScheme: ColorScheme) {
            self.colorScheme = colorScheme
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { fatalError("not used") }

        deinit {
            for observer in observers {
                NotificationCenter.default.removeObserver(observer)
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observeWindow(window)
            apply()
        }

        private func observeWindow(_ newWindow: NSWindow?) {
            guard observedWindow !== newWindow else { return }
            for observer in observers {
                NotificationCenter.default.removeObserver(observer)
            }
            observers.removeAll()
            observedWindow = newWindow
            guard let newWindow else { return }
            let names: [Notification.Name] = [
                NSWindow.didExitFullScreenNotification,
                NSWindow.didDeminiaturizeNotification,
            ]
            for name in names {
                let token = NotificationCenter.default.addObserver(
                    forName: name,
                    object: newWindow,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.apply()
                    }
                }
                observers.append(token)
            }
        }

        func apply() {
            guard let window else { return }
            observeWindow(window)
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            if !window.styleMask.contains(.fullSizeContentView) {
                window.styleMask.insert(.fullSizeContentView)
            }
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
            if event.clickCount == 2 {
                window?.performZoom(nil)
            } else {
                window?.performDrag(with: event)
            }
        }
    }
}
