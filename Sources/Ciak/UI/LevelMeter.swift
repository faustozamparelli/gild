import QuartzCore
import SwiftUI

/// Microphone peak meter (-60...0 dBFS). Updated straight from the engine's
/// level callback on a Core Animation layer, so the ~15 updates a second
/// cost almost nothing and never re-render SwiftUI views.
struct LevelMeter: NSViewRepresentable {
    let state: AppState

    func makeNSView(context: Context) -> MeterView {
        let view = MeterView()
        view.state = state
        state.onMicLevel = { [weak view] level in view?.show(level) }
        return view
    }

    func updateNSView(_ view: MeterView, context: Context) {}

    static func dismantleNSView(_ view: MeterView, coordinator: ()) {
        MainActor.assumeIsolated {
            view.state?.onMicLevel = nil
        }
    }

    final class MeterView: NSView {
        weak var state: AppState?
        private let fill = CALayer()
        private var lastLevel = AudioLevel()

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.cornerRadius = 3
            fill.cornerRadius = 3
            fill.anchorPoint = .zero
            layer?.addSublayer(fill)
            updateTrackColor()
        }

        required init?(coder: NSCoder) { fatalError("not used") }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            updateTrackColor()
            show(lastLevel)
        }

        override func layout() {
            super.layout()
            show(lastLevel)
        }

        private func updateTrackColor() {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.12).cgColor
                CATransaction.commit()
            }
        }

        func show(_ level: AudioLevel) {
            lastLevel = level
            let fraction = CGFloat(max(0, min(1, (level.peak + 60) / 60)))
            effectiveAppearance.performAsCurrentDrawingAppearance {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                fill.frame = CGRect(x: 0, y: 0, width: bounds.width * fraction, height: bounds.height)
                fill.backgroundColor = (level.peak > -6 ? NSColor.systemRed : NSColor.systemGreen).cgColor
                CATransaction.commit()
            }
        }
    }
}
