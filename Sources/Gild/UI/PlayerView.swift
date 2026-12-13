import AVFoundation
import QuartzCore
import SwiftUI

/// Shows an AVPlayer's picture (the edited video) without any controls.
struct PlayerView: NSViewRepresentable {
    let player: AVPlayer
    var isVisible: Bool = true

    func makeNSView(context: Context) -> VideoView {
        let view = VideoView(player: player)
        view.setVisible(isVisible)
        return view
    }

    func updateNSView(_ view: VideoView, context: Context) {
        if view.playerLayer.player !== player {
            view.playerLayer.player = player
        }
        view.setVisible(isVisible)
    }

    final class VideoView: NSView {
        let playerLayer: AVPlayerLayer

        init(player: AVPlayer) {
            playerLayer = AVPlayerLayer(player: player)
            playerLayer.videoGravity = .resizeAspect
            playerLayer.backgroundColor = NSColor.black.cgColor
            super.init(frame: .zero)
            wantsLayer = true
            layer?.backgroundColor = NSColor.black.cgColor
            layer?.addSublayer(playerLayer)
        }

        required init?(coder: NSCoder) { fatalError("not used") }

        func setVisible(_ visible: Bool) {
            guard isHidden == visible else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            isHidden = !visible
            CATransaction.commit()
        }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            playerLayer.frame = bounds
            CATransaction.commit()
        }
    }
}
