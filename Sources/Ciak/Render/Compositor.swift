import AVFoundation
import CoreImage
import Metal

/// What the compositor draws for one stretch of the edited video (one clip).
/// Immutable, so sharing it with the compositor's queue is safe.
final class FrameInstruction: NSObject, AVVideoCompositionInstructionProtocol, @unchecked Sendable {
    let timeRange: CMTimeRange
    let enablePostProcessing = false
    let containsTweening = true
    let requiredSourceTrackIDs: [NSValue]?
    let passthroughTrackID = kCMPersistentTrackID_Invalid

    /// Already resolved for the sources the clip has.
    let layout: ClipLayout
    let screenTrackID: CMPersistentTrackID?
    let cameraTrackID: CMPersistentTrackID?
    let style: VideoStyle

    init(timeRange: CMTimeRange, layout: ClipLayout, screenTrackID: CMPersistentTrackID?,
         cameraTrackID: CMPersistentTrackID?, style: VideoStyle) {
        self.timeRange = timeRange
        self.layout = layout
        self.style = style
        // Only ask for the sources this layout draws, so the others are not decoded.
        self.screenTrackID = layout == .face ? nil : screenTrackID
        self.cameraTrackID = layout == .screen ? nil : cameraTrackID
        requiredSourceTrackIDs = [self.screenTrackID, self.cameraTrackID].compactMap { $0 }.map { NSNumber(value: $0) }
    }
}

/// Draws each frame of the edited video with Core Image on the GPU:
/// background (with shadows), then the screen with rounded corners, then
/// the camera (mirrored, filling its circle or rectangle). Used by both the
/// preview player and the export, so they look the same.
///
/// The static part (background and shadows) is drawn once per geometry into
/// a GPU-backed buffer and reused; each frame only scales and masks the two
/// sources over it.
final class Compositor: NSObject, AVVideoCompositing {
    /// One Metal-backed context for the whole app (contexts are expensive).
    static let context: CIContext = {
        let options: [CIContextOption: Any] = [.cacheIntermediates: false, .name: "Ciak"]
        if let device = MTLCreateSystemDefaultDevice() { return CIContext(mtlDevice: device, options: options) }
        return CIContext(options: options)
    }()
    static let outputColorSpace = CGColorSpace(name: CGColorSpace.itur_709) ?? CGColorSpaceCreateDeviceRGB()

    let sourcePixelBufferAttributes: [String: any Sendable]? = [
        kCVPixelBufferPixelFormatTypeKey as String: [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                                     kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                                     kCVPixelFormatType_32BGRA],
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ]
    let requiredPixelBufferAttributesForRenderContext: [String: any Sendable] = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ]

    private let queue = DispatchQueue(label: "dev.ciak.compositor", qos: .userInitiated)
    // Queue state.
    private var backdrops: [BackdropKey: CIImage] = [:]

    private struct BackdropKey: Hashable {
        var geometry: FrameGeometry
        var background: String
        var image: String?
    }

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {
        queue.sync { backdrops.removeAll() }
    }

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        queue.async { [self] in
            guard let instruction = request.videoCompositionInstruction as? FrameInstruction,
                  let output = request.renderContext.newPixelBuffer() else {
                request.finish(with: NSError(domain: "Ciak", code: 1, userInfo: [NSLocalizedDescriptionKey: "No frame to draw"]))
                return
            }
            let image = frame(for: instruction, request: request)
            Self.context.render(image, to: output, bounds: CGRect(origin: .zero, size: request.renderContext.size),
                                colorSpace: Self.outputColorSpace)
            request.finish(withComposedVideoFrame: output)
        }
    }

    func cancelAllPendingVideoCompositionRequests() {}

    private func frame(for instruction: FrameInstruction, request: AVAsynchronousVideoCompositionRequest) -> CIImage {
        let canvas = request.renderContext.size
        let screenBuffer = instruction.screenTrackID.flatMap { request.sourceFrame(byTrackID: $0) }
        let cameraBuffer = instruction.cameraTrackID.flatMap { request.sourceFrame(byTrackID: $0) }
        let screenSize = screenBuffer.map { CGSize(width: CVPixelBufferGetWidth($0), height: CVPixelBufferGetHeight($0)) }
        let geometry = FrameGeometry(layout: instruction.layout, canvas: canvas, style: instruction.style, screenSize: screenSize)

        var image = backdrop(geometry, style: instruction.style)
        if let rect = geometry.screenRect, let screenBuffer {
            let source = CIImage(cvPixelBuffer: screenBuffer)
            let placed = source.samplingLinear()
                .transformed(by: CGAffineTransform(scaleX: rect.width / source.extent.width, y: rect.height / source.extent.height)
                    .concatenating(CGAffineTransform(translationX: rect.minX, y: rect.minY)))
            image = Self.masked(placed, over: image, rect: rect, radius: geometry.screenRadius)
        }
        if let rect = geometry.cameraRect, let cameraBuffer {
            let placed = Self.fill(CIImage(cvPixelBuffer: cameraBuffer), into: rect, mirrored: true)
            image = Self.masked(placed, over: image, rect: rect, radius: geometry.cameraRadius)
        }
        return image.cropped(to: CGRect(origin: .zero, size: canvas))
    }

    /// `source` scaled to cover `rect` (center crop), optionally mirrored left-right.
    static func fill(_ source: CIImage, into rect: CGRect, mirrored: Bool) -> CIImage {
        let extent = source.extent
        let scale = max(rect.width / extent.width, rect.height / extent.height)
        let transform = CGAffineTransform(translationX: -extent.midX, y: -extent.midY)
            .concatenating(CGAffineTransform(scaleX: mirrored ? -scale : scale, y: scale))
            .concatenating(CGAffineTransform(translationX: rect.midX, y: rect.midY))
        return source.samplingLinear().transformed(by: transform).cropped(to: rect)
    }

    /// `image` drawn over `background` inside a rounded rectangle (a circle
    /// when the radius is half the side).
    static func masked(_ image: CIImage, over background: CIImage, rect: CGRect, radius: CGFloat) -> CIImage {
        guard radius > 0.5 else { return image.cropped(to: rect).composited(over: background) }
        let mask = roundedRect(rect, radius: radius, color: .white)
        return image.applyingFilter("CIBlendWithAlphaMask", parameters: [
            kCIInputBackgroundImageKey: background,
            kCIInputMaskImageKey: mask,
        ])
    }

    static func roundedRect(_ rect: CGRect, radius: CGFloat, color: CIColor) -> CIImage {
        CIFilter(name: "CIRoundedRectangleGenerator", parameters: [
            "inputExtent": CIVector(cgRect: rect),
            "inputRadius": min(radius, min(rect.width, rect.height) / 2),
            "inputColor": color,
        ])?.outputImage ?? CIImage(color: color).cropped(to: rect)
    }

    // MARK: Backdrop

    /// Background plus shadows under the screen and camera, drawn once into
    /// a GPU-backed buffer so frames only reference it.
    private func backdrop(_ geometry: FrameGeometry, style: VideoStyle) -> CIImage {
        let key = BackdropKey(geometry: geometry, background: style.background, image: style.backgroundImagePath)
        if let cached = backdrops[key] { return cached }
        let canvas = CGRect(origin: .zero, size: geometry.canvas)
        var image = geometry.showsBackground ? Self.background(style, size: geometry.canvas) : CIImage(color: .black).cropped(to: canvas)
        if geometry.shadow {
            let k = geometry.canvas.height / 1080
            for (rect, radius) in [(geometry.screenRect, geometry.screenRadius), (geometry.cameraRect, geometry.cameraRadius)] {
                guard let rect else { continue }
                let shape = Self.roundedRect(rect, radius: radius, color: CIColor(red: 0, green: 0, blue: 0, alpha: 0.55))
                let shadow = shape.clampedToExtent().cropped(to: rect.insetBy(dx: -80 * k, dy: -80 * k))
                    .applyingGaussianBlur(sigma: 18 * k)
                    .transformed(by: CGAffineTransform(translationX: 0, y: -10 * k))
                image = shadow.composited(over: image)
            }
        }
        image = image.cropped(to: canvas)
        let rendered = Self.renderToBuffer(image, size: geometry.canvas) ?? image
        backdrops[key] = rendered
        return rendered
    }

    private static func renderToBuffer(_ image: CIImage, size: CGSize) -> CIImage? {
        var buffer: CVPixelBuffer?
        let attributes: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
                                         kCVPixelBufferMetalCompatibilityKey as String: true]
        CVPixelBufferCreate(nil, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA, attributes as CFDictionary, &buffer)
        guard let buffer else { return nil }
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        context.render(image, to: buffer, bounds: CGRect(origin: .zero, size: size), colorSpace: space)
        return CIImage(cvPixelBuffer: buffer, options: [.colorSpace: space])
    }

    /// The style's background filling `size`: an image (center-cropped), a
    /// gradient from top-left to bottom-right, or a solid color.
    static func background(_ style: VideoStyle, size: CGSize) -> CIImage {
        let rect = CGRect(origin: .zero, size: size)
        if let path = style.backgroundImagePath, let source = CIImage(contentsOf: URL(fileURLWithPath: path)) {
            return fill(source, into: rect, mirrored: false)
        }
        let preset = BackgroundPreset.named(style.background)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        func color(_ c: [Double]) -> CIColor { CIColor(red: c[0], green: c[1], blue: c[2], alpha: 1, colorSpace: space)! }
        if preset.from == preset.to { return CIImage(color: color(preset.from)).cropped(to: rect) }
        let gradient = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: size.height),
            "inputPoint1": CIVector(x: size.width, y: 0),
            "inputColor0": color(preset.from),
            "inputColor1": color(preset.to),
        ])?.outputImage ?? CIImage(color: color(preset.from))
        return gradient.cropped(to: rect)
    }
}
