import AppKit
import AVFoundation
import CoreImage
import CoreText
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
    let captions: [CaptionCue]
    let autoZoom: AutoZoomTrack?

    init(timeRange: CMTimeRange, layout: ClipLayout, screenTrackID: CMPersistentTrackID?,
         cameraTrackID: CMPersistentTrackID?, style: VideoStyle, captions: [CaptionCue] = [],
         autoZoom: AutoZoomTrack? = nil) {
        self.timeRange = timeRange
        self.layout = layout
        self.style = style
        self.captions = captions
        self.autoZoom = autoZoom
        // Only ask for the sources this layout draws, so the others are not decoded.
        self.screenTrackID = layout.usesScreen ? screenTrackID : nil
        self.cameraTrackID = layout.usesCamera ? cameraTrackID : nil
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
    private var overlayShadows: [OverlayShadowKey: CIImage] = [:]
    private var captionImages: [CaptionCacheKey: CIImage] = [:]

    private struct BackdropKey: Hashable {
        var geometry: FrameGeometry
        var background: String
        var image: String?
    }

    private struct OverlayShadowKey: Hashable {
        var rect: CGRect
        var radius: CGFloat
        var canvas: CGSize
    }

    private struct CaptionCacheKey: Hashable {
        var cue: CaptionCue
        var activeWordIndex: Int?
        var canvas: CGSize
    }

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {
        queue.sync {
            backdrops.removeAll()
            overlayShadows.removeAll()
            captionImages.removeAll()
        }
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

        func drawScreen(over background: CIImage) -> CIImage {
            guard let rect = geometry.screenRect, let screenBuffer else { return background }
            var source = CIImage(cvPixelBuffer: screenBuffer)
            if let zoom = instruction.autoZoom, !zoom.isEmpty {
                let z = zoom.state(at: request.compositionTime.seconds)
                if z.scale > 1.001 {
                    let extent = source.extent
                    let cropW = extent.width / z.scale
                    let cropH = extent.height / z.scale
                    // Core Image Y=0 is bottom, cursor Y=0 is top.
                    let cx = extent.minX + z.focusX * extent.width
                    let cy = extent.minY + (1.0 - z.focusY) * extent.height
                    let cropX = min(max(cx - cropW / 2, extent.minX), extent.maxX - cropW)
                    let cropY = min(max(cy - cropH / 2, extent.minY), extent.maxY - cropH)
                    source = source.cropped(to: CGRect(x: cropX, y: cropY, width: cropW, height: cropH))
                }
            }
            let extent = source.extent
            let placed = source.samplingLinear()
                .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY)
                    .concatenating(CGAffineTransform(scaleX: rect.width / extent.width, y: rect.height / extent.height))
                    .concatenating(CGAffineTransform(translationX: rect.minX, y: rect.minY)))
            return Self.masked(placed, over: background, rect: rect, radius: geometry.screenRadius)
        }

        func drawCamera(over background: CIImage) -> CIImage {
            guard let rect = geometry.cameraRect, let cameraBuffer else { return background }
            let placed = Self.fill(CIImage(cvPixelBuffer: cameraBuffer), into: rect, mirrored: instruction.style.mirrorCamera)
            return Self.masked(placed, over: background, rect: rect, radius: geometry.cameraRadius)
        }

        if geometry.cameraOnTop {
            image = drawScreen(over: image)
            if geometry.hasFloatingOverlay && geometry.shadow, let rect = geometry.cameraRect, cameraBuffer != nil {
                image = overlayShadow(for: rect, radius: geometry.cameraRadius, canvas: canvas).composited(over: image)
            }
            image = drawCamera(over: image)
        } else {
            image = drawCamera(over: image)
            if geometry.hasFloatingOverlay && geometry.shadow, let rect = geometry.screenRect, screenBuffer != nil {
                image = overlayShadow(for: rect, radius: geometry.screenRadius, canvas: canvas).composited(over: image)
            }
            image = drawScreen(over: image)
        }

        if !instruction.captions.isEmpty {
            let t = request.compositionTime.seconds
            if let cue = Self.cue(at: t, in: instruction.captions) {
                let activeIndex = cue.words.lastIndex { $0.start <= t }
                let caption = captionImage(for: cue, activeWordIndex: activeIndex, canvas: canvas)
                image = caption.composited(over: image)
            }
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

    // MARK: Shadows & Backdrop

    /// Studio-quality two-layer directional drop shadow (contact + soft downward key)
    /// that avoids bleeding above rectangular cards and screens.
    static func dropShadow(for rect: CGRect, radius: CGFloat, canvas: CGSize) -> CIImage {
        let k = canvas.height / 1080
        let isCircular = radius >= min(rect.width, rect.height) * 0.45
        let shadowBounds = rect.insetBy(dx: -110 * k, dy: -110 * k)
        let clear = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0)).cropped(to: shadowBounds)

        func blurred(_ shape: CIImage, sigma: CGFloat, dy: CGFloat) -> CIImage {
            shape.composited(over: clear)
                .applyingGaussianBlur(sigma: sigma)
                .transformed(by: CGAffineTransform(translationX: 0, y: dy))
                .cropped(to: shadowBounds)
        }

        if isCircular {
            let contactRect = rect.insetBy(dx: 1 * k, dy: 1 * k)
            let contact = blurred(
                roundedRect(contactRect, radius: max(0, radius - 1 * k), color: CIColor(red: 0, green: 0, blue: 0, alpha: 0.20)),
                sigma: 4 * k, dy: -3 * k
            )
            let keyRect = rect.insetBy(dx: 4 * k, dy: 4 * k)
            let key = blurred(
                roundedRect(keyRect, radius: max(0, radius - 4 * k), color: CIColor(red: 0, green: 0, blue: 0, alpha: 0.34)),
                sigma: 16 * k, dy: -14 * k
            )
            return contact.composited(over: key).cropped(to: shadowBounds)
        } else {
            let contactRect = CGRect(
                x: rect.minX + 2 * k,
                y: rect.minY,
                width: max(4, rect.width - 4 * k),
                height: max(4, rect.height - 4 * k)
            )
            let contact = blurred(
                roundedRect(contactRect, radius: radius, color: CIColor(red: 0, green: 0, blue: 0, alpha: 0.16)),
                sigma: 5 * k, dy: -4 * k
            )
            let keyDX = min(18 * k, rect.width * 0.06)
            let keyTopInset = min(48 * k, rect.height * 0.20)
            let keyRect = CGRect(
                x: rect.minX + keyDX,
                y: rect.minY,
                width: max(4, rect.width - keyDX * 2),
                height: max(4, rect.height - keyTopInset)
            )
            let key = blurred(
                roundedRect(keyRect, radius: radius, color: CIColor(red: 0, green: 0, blue: 0, alpha: 0.34)),
                sigma: 26 * k, dy: -22 * k
            )
            return contact.composited(over: key).cropped(to: shadowBounds)
        }
    }

    private func overlayShadow(for rect: CGRect, radius: CGFloat, canvas: CGSize) -> CIImage {
        let key = OverlayShadowKey(rect: rect, radius: radius, canvas: canvas)
        if let cached = overlayShadows[key] { return cached }
        let k = canvas.height / 1080
        let raw = Self.dropShadow(for: rect, radius: radius, canvas: canvas)
        let bounds = rect.insetBy(dx: -110 * k, dy: -110 * k)
            .integral
            .intersection(CGRect(origin: .zero, size: canvas))
        guard !bounds.isEmpty else { return raw }
        let localRect = CGRect(origin: .zero, size: bounds.size)
        let clear = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0)).cropped(to: localRect)
        let shifted = raw.cropped(to: bounds)
            .transformed(by: CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY))
            .composited(over: clear)
        let rendered = Self.renderToBuffer(shifted, size: bounds.size)?
            .transformed(by: CGAffineTransform(translationX: bounds.minX, y: bounds.minY))
            ?? raw
        if overlayShadows.count > 16 { overlayShadows.removeAll(keepingCapacity: true) }
        overlayShadows[key] = rendered
        return rendered
    }

    /// Background plus base-layer shadows, drawn once into a GPU-backed buffer
    /// so frames only reference it. Floating overlay shadows are drawn later,
    /// right before the overlay itself.
    private func backdrop(_ geometry: FrameGeometry, style: VideoStyle) -> CIImage {
        let key = BackdropKey(geometry: geometry, background: style.background, image: style.backgroundImagePath)
        if let cached = backdrops[key] { return cached }
        let canvas = CGRect(origin: .zero, size: geometry.canvas)
        var image = geometry.showsBackground ? Self.background(style, size: geometry.canvas) : CIImage(color: .black).cropped(to: canvas)
        if geometry.shadow && geometry.showsBackground {
            let shadowTargets: [(CGRect?, CGFloat)] = if geometry.hasFloatingOverlay {
                geometry.cameraOnTop
                    ? [(geometry.screenRect, geometry.screenRadius)]
                    : [(geometry.cameraRect, geometry.cameraRadius)]
            } else {
                [(geometry.screenRect, geometry.screenRadius), (geometry.cameraRect, geometry.cameraRadius)]
            }
            for (rect, radius) in shadowTargets {
                guard let rect else { continue }
                image = Self.dropShadow(for: rect, radius: radius, canvas: geometry.canvas).composited(over: image)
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

    // MARK: Captions

    private static func cue(at time: Double, in captions: [CaptionCue]) -> CaptionCue? {
        var low = 0
        var high = captions.count - 1
        while low <= high {
            let mid = (low + high) / 2
            let cue = captions[mid]
            if time < cue.start {
                high = mid - 1
            } else if time > cue.end {
                low = mid + 1
            } else {
                return cue
            }
        }
        return nil
    }

    private func captionImage(for cue: CaptionCue, activeWordIndex: Int?, canvas: CGSize) -> CIImage {
        let key = CaptionCacheKey(cue: cue, activeWordIndex: activeWordIndex, canvas: canvas)
        if let cached = captionImages[key] { return cached }

        let k = canvas.height / 1080
        let fontSize = 36 * k
        let baseFont = NSFont.systemFont(ofSize: fontSize, weight: .bold)
        let font = baseFont.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: fontSize) } ?? baseFont

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byWordWrapping

        let attributed = NSMutableAttributedString()
        for (index, word) in cue.words.enumerated() {
            if index > 0 {
                attributed.append(NSAttributedString(string: " ", attributes: [
                    .font: font,
                    .foregroundColor: NSColor(white: 1.0, alpha: 0.78),
                    .paragraphStyle: paragraph,
                ]))
            }
            let alpha: CGFloat = (index == activeWordIndex) ? 1.0 : 0.78
            attributed.append(NSAttributedString(string: word.text, attributes: [
                .font: font,
                .foregroundColor: NSColor(white: 1.0, alpha: alpha),
                .paragraphStyle: paragraph,
            ]))
        }

        let maxTextWidth = canvas.width * 0.72
        let framesetter = CTFramesetterCreateWithAttributedString(attributed as CFAttributedString)
        var fitRange = CFRange(location: 0, length: 0)
        let measured = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter,
            CFRange(location: 0, length: attributed.length),
            nil,
            CGSize(width: maxTextWidth, height: canvas.height * 0.35),
            &fitRange
        )
        let textWidth = ceil(measured.width) + 4
        let textHeight = ceil(measured.height) + 2
        let padX = (24 * k).rounded()
        let padY = (12 * k).rounded()
        let pillWidth = textWidth + padX * 2
        let pillHeight = textHeight + padY * 2
        let cornerRadius = 14 * k
        let bottomMargin = (54 * k).rounded()
        let pillX = ((canvas.width - pillWidth) / 2).rounded()
        let pillY = bottomMargin

        let pixelWidth = max(1, Int(ceil(pillWidth)))
        let pixelHeight = max(1, Int(ceil(pillHeight)))
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: pixelWidth * 4,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return CIImage.empty()
        }

        ctx.clear(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setShouldSmoothFonts(true)

        let pillRect = CGRect(x: 0, y: 0, width: pillWidth, height: pillHeight)
        let pillPath = CGPath(roundedRect: pillRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
        ctx.setFillColor(CGColor(colorSpace: space, components: [0, 0, 0, 0.74])!)
        ctx.addPath(pillPath)
        ctx.fillPath()

        let textRect = CGRect(x: padX, y: padY, width: textWidth, height: textHeight)
        let textPath = CGPath(rect: textRect, transform: nil)
        let ctFrame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: attributed.length), textPath, nil)
        CTFrameDraw(ctFrame, ctx)

        guard let cgImage = ctx.makeImage() else { return CIImage.empty() }
        let ciImage = CIImage(cgImage: cgImage)
            .transformed(by: CGAffineTransform(translationX: pillX, y: pillY))
        if captionImages.count > 48 { captionImages.removeAll(keepingCapacity: true) }
        captionImages[key] = ciImage
        return ciImage
    }
}
