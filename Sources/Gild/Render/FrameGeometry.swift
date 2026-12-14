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
    /// False for full-frame camera layouts, where the camera covers the whole canvas.
    var showsBackground = true
    var shadow = false
    var hasFloatingOverlay: Bool
    var cameraOnTop: Bool

    init(layout: ClipLayout, canvas: CGSize, style: VideoStyle, screenSize: CGSize?) {
        self.canvas = canvas
        self.hasFloatingOverlay = layout.hasFloatingOverlay
        self.cameraOnTop = layout.cameraOnTop
        let k = canvas.height / 1080
        let bounds = CGRect(origin: .zero, size: canvas)
        let maxPad = max(0, min(canvas.width - 64, canvas.height - 64) / 2)
        let pad = min(max(0, style.padding * k), maxPad)
        let inner = bounds.insetBy(dx: pad, dy: pad)
        let gap = (24 * k).rounded()
        let radius = style.cornerRadius * k
        shadow = style.shadow
        let screen = screenSize ?? CGSize(width: 16, height: 9)

        switch layout {
        case .face:
            cameraRect = bounds
            showsBackground = false
            shadow = false
        case .faceFramed:
            cameraRect = CGRect(x: inner.minX.rounded(), y: inner.minY.rounded(),
                                width: inner.width.rounded(), height: inner.height.rounded())
            cameraRadius = radius
        case .screen:
            screenRect = Self.fit(screen, in: inner)
            screenRadius = radius
        case .screenWithFace:
            screenRect = Self.fit(screen, in: inner)
            screenRadius = radius
            let d = (style.bubbleSize * canvas.height).rounded()
            cameraRect = Self.cornerRect(size: CGSize(width: d, height: d), corner: style.bubbleCorner, canvas: canvas, margin: style.cameraMargin * k)
            cameraRadius = d / 2
        case .screenWithCard:
            screenRect = Self.fit(screen, in: inner)
            screenRadius = radius
            let h = (style.bubbleSize * canvas.height).rounded()
            let w = (h * 16 / 9).rounded()
            cameraRect = Self.cornerRect(size: CGSize(width: w, height: h), corner: style.bubbleCorner, canvas: canvas, margin: style.cameraMargin * k)
            cameraRadius = 16 * k
        case .sideBySide:
            let (leftScreen, leftCamera) = Self.sideBySideRects(
                screen: screen, inner: inner, cameraRatio: 0.3, gap: gap,
                cameraFirst: style.swapSides
            )
            screenRect = leftScreen
            cameraRect = leftCamera
            screenRadius = radius
            cameraRadius = radius
        case .splitFiftyFifty:
            let halfWidth = ((inner.width - gap) / 2).rounded()
            let fitted = Self.fit(screen, in: CGRect(origin: .zero, size: CGSize(width: halfWidth, height: inner.height)))
            let total = fitted.width + gap + halfWidth
            let x0 = (inner.midX - total / 2).rounded()
            let y0 = (inner.midY - fitted.height / 2).rounded()
            if style.swapSides {
                cameraRect = CGRect(x: x0, y: y0, width: halfWidth, height: fitted.height)
                screenRect = CGRect(x: x0 + halfWidth + gap, y: y0, width: fitted.width, height: fitted.height)
            } else {
                screenRect = CGRect(x: x0, y: y0, width: fitted.width, height: fitted.height)
                cameraRect = CGRect(x: x0 + fitted.width + gap, y: y0, width: halfWidth, height: fitted.height)
            }
            screenRadius = radius
            cameraRadius = radius
        case .faceWithScreen:
            cameraRect = bounds
            showsBackground = false
            let targetHeight = (style.bubbleSize * canvas.height).rounded()
            let aspect = screen.width / max(screen.height, 1)
            let maxWidth = (0.45 * canvas.width).rounded()
            var w = (targetHeight * aspect).rounded()
            var h = targetHeight
            if w > maxWidth {
                w = maxWidth
                h = (w / max(aspect, 0.1)).rounded()
            }
            screenRect = Self.cornerRect(size: CGSize(width: w, height: h), corner: style.bubbleCorner, canvas: canvas, margin: style.cameraMargin * k)
            screenRadius = 16 * k
        }
    }

    private static func sideBySideRects(screen: CGSize, inner: CGRect, cameraRatio: CGFloat,
                                        gap: CGFloat, cameraFirst: Bool) -> (screen: CGRect, camera: CGRect) {
        let cameraWidth = (inner.width * cameraRatio).rounded()
        let area = CGSize(width: inner.width - cameraWidth - gap, height: inner.height)
        let fitted = fit(screen, in: CGRect(origin: .zero, size: area))
        let total = fitted.width + gap + cameraWidth
        let x0 = (inner.midX - total / 2).rounded()
        let y0 = (inner.midY - fitted.height / 2).rounded()
        if cameraFirst {
            let camera = CGRect(x: x0, y: y0, width: cameraWidth, height: fitted.height)
            let screenRect = CGRect(x: x0 + cameraWidth + gap, y: y0, width: fitted.width, height: fitted.height)
            return (screenRect, camera)
        } else {
            let screenRect = CGRect(x: x0, y: y0, width: fitted.width, height: fitted.height)
            let camera = CGRect(x: x0 + fitted.width + gap, y: y0, width: cameraWidth, height: fitted.height)
            return (screenRect, camera)
        }
    }

    private static func cornerRect(size: CGSize, corner: BubbleCorner, canvas: CGSize, margin: CGFloat) -> CGRect {
        let m = margin.rounded()
        let x = (corner == .topLeft || corner == .bottomLeft) ? m : canvas.width - m - size.width
        let y = (corner == .bottomLeft || corner == .bottomRight) ? m : canvas.height - m - size.height
        return CGRect(x: x.rounded(), y: y.rounded(), width: size.width, height: size.height)
    }

    /// `size` scaled to fit inside `rect`, centered, on whole pixels.
    static func fit(_ size: CGSize, in rect: CGRect) -> CGRect {
        let availW = max(0, rect.width)
        let availH = max(0, rect.height)
        let scale = min(availW / max(size.width, 1), availH / max(size.height, 1))
        let w = (size.width * scale).rounded()
        let h = (size.height * scale).rounded()
        return CGRect(x: (rect.midX - w / 2).rounded(), y: (rect.midY - h / 2).rounded(), width: w, height: h)
    }
}
