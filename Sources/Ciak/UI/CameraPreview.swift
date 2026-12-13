import AVFoundation
import QuartzCore
import SwiftUI

/// Live camera picture straight from the capture session (no copies).
struct CameraPreview: NSViewRepresentable {
    let session: AVCaptureSession
    var mirrored: Bool = true

    func makeNSView(context: Context) -> PreviewView {
        let view = PreviewView(session: session)
        view.setMirrored(mirrored)
        return view
    }

    func updateNSView(_ view: PreviewView, context: Context) {
        if view.previewLayer.session !== session {
            view.previewLayer.session = session
        }
        view.setMirrored(mirrored)
    }

    final class PreviewView: NSView {
        let previewLayer: AVCaptureVideoPreviewLayer
        private var mirrored = true

        init(session: AVCaptureSession) {
            previewLayer = AVCaptureVideoPreviewLayer(session: session)
            previewLayer.videoGravity = .resizeAspect
            super.init(frame: .zero)
            wantsLayer = true
            layer?.backgroundColor = NSColor.black.cgColor
            layer?.addSublayer(previewLayer)
        }

        required init?(coder: NSCoder) { fatalError("not used") }

        func setMirrored(_ value: Bool) {
            mirrored = value
            applyLayerGeometry()
        }

        override func layout() {
            super.layout()
            applyLayerGeometry()
        }

        private func applyLayerGeometry() {
            if let connection = previewLayer.connection, connection.isVideoMirroringSupported {
                if connection.automaticallyAdjustsVideoMirroring {
                    connection.automaticallyAdjustsVideoMirroring = false
                }
                if connection.isVideoMirrored {
                    connection.isVideoMirrored = false
                }
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            previewLayer.bounds = bounds
            previewLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
            previewLayer.transform = mirrored ? CATransform3DMakeScale(-1, 1, 1) : CATransform3DIdentity
            CATransaction.commit()
        }
    }
}
