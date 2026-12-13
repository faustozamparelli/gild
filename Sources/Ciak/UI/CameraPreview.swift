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
        view.setSession(session)
        view.setMirrored(mirrored)
    }

    final class PreviewView: NSView {
        let previewLayer: AVCaptureVideoPreviewLayer
        private var mirrored = true
        private weak var observedSession: AVCaptureSession?
        private var sessionObserver: NSObjectProtocol?
        private var connectionObservation: NSKeyValueObservation?

        init(session: AVCaptureSession) {
            previewLayer = AVCaptureVideoPreviewLayer(session: session)
            previewLayer.videoGravity = .resizeAspect
            super.init(frame: .zero)
            wantsLayer = true
            layer?.backgroundColor = NSColor.black.cgColor
            layer?.addSublayer(previewLayer)
            observeSession(session)
            connectionObservation = previewLayer.observe(\.connection, options: [.new]) { [weak self] _, _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated { self?.applyLayerGeometry() }
                } else {
                    DispatchQueue.main.async { [weak self] in
                        MainActor.assumeIsolated { self?.applyLayerGeometry() }
                    }
                }
            }
        }

        required init?(coder: NSCoder) { fatalError("not used") }

        deinit {
            if let sessionObserver {
                NotificationCenter.default.removeObserver(sessionObserver)
            }
            connectionObservation?.invalidate()
        }

        func setSession(_ session: AVCaptureSession) {
            if previewLayer.session !== session {
                previewLayer.session = session
            }
            observeSession(session)
        }

        private func observeSession(_ session: AVCaptureSession) {
            guard observedSession !== session else { return }
            if let sessionObserver {
                NotificationCenter.default.removeObserver(sessionObserver)
                self.sessionObserver = nil
            }
            observedSession = session
            sessionObserver = NotificationCenter.default.addObserver(
                forName: AVCaptureSession.didStartRunningNotification,
                object: session,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.applyLayerGeometry()
                }
            }
        }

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
