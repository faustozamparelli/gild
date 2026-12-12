import CoreGraphics

/// Where the screen and camera go on the canvas for one layout. Core Image
/// coordinates (origin bottom-left), in pixels of the render size; style
/// lengths are given for a 1080-pixel-high canvas and scaled.
struct FrameGeometry: Hashable {
    var canvas: CGSize
    var screenRect: CGRect?
    var cameraRect: CGRect?
    var screenRadius: CGFloat = 0
    var cameraRadius: CGFloat = 0
    /// False for the Face layout, where the camera covers the whole canvas.
    var showsBackground = true
    var shadow = false

    init(layout: ClipLayout, canvas: CGSize, style: VideoStyle, screenSize: CGSize?) {
        self.canvas = canvas
        let k = canvas.height / 1080
        let bounds = CGRect(origin: .zero, size: canvas)
        let inner = bounds.insetBy(dx: style.padding * k, dy: style.padding * k)
        let radius = style.cornerRadius * k
        shadow = style.shadow
        let screen = screenSize ?? CGSize(width: 16, height: 9)

        switch layout {
        case .face:
            cameraRect = bounds
            showsBackground = false
            shadow = false
        case .screen:
            screenRect = Self.fit(screen, in: inner)
            screenRadius = radius
        case .screenWithFace:
            let fitted = Self.fit(screen, in: inner)
            screenRect = fitted
            screenRadius = radius
            let d = (style.bubbleSize * canvas.height).rounded()
            let margin = 36 * k
            let x = style.bubbleCorner == .topLeft || style.bubbleCorner == .bottomLeft ? margin : canvas.width - margin - d
            let y = style.bubbleCorner == .bottomLeft || style.bubbleCorner == .bottomRight ? margin : canvas.height - margin - d
            cameraRect = CGRect(x: x, y: y, width: d, height: d)
            cameraRadius = d / 2
        case .sideBySide:
            let gap = 24 * k
            let cameraWidth = (inner.width * 0.3).rounded()
            let area = CGSize(width: inner.width - cameraWidth - gap, height: inner.height)
            let fitted = Self.fit(screen, in: CGRect(origin: .zero, size: area))
            let total = fitted.width + gap + cameraWidth
            let x0 = (inner.midX - total / 2).rounded()
            let y0 = (inner.midY - fitted.height / 2).rounded()
            screenRect = CGRect(x: x0, y: y0, width: fitted.width, height: fitted.height)
            cameraRect = CGRect(x: x0 + fitted.width + gap, y: y0, width: cameraWidth, height: fitted.height)
            screenRadius = radius
            cameraRadius = radius
        }
    }

    /// `size` scaled to fit inside `rect`, centered, on whole pixels.
    static func fit(_ size: CGSize, in rect: CGRect) -> CGRect {
        let scale = min(rect.width / max(size.width, 1), rect.height / max(size.height, 1))
        let w = (size.width * scale).rounded()
        let h = (size.height * scale).rounded()
        return CGRect(x: (rect.midX - w / 2).rounded(), y: (rect.midY - h / 2).rounded(), width: w, height: h)
    }
}
