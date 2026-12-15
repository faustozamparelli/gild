import AVFoundation
import CoreImage
import CoreText
import ImageIO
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
    let showWatermark: Bool
    /// Texts of this clip with their times in the edited video (seconds).
    let texts: [PlacedText]

    struct PlacedText {
        var text: ClipText
        var start: Double
        var end: Double
        var fadesIn = true
        var fadesOut = true
    }

    init(timeRange: CMTimeRange, layout: ClipLayout, screenTrackID: CMPersistentTrackID?,
         cameraTrackID: CMPersistentTrackID?, style: VideoStyle, captions: [CaptionCue] = [],
         autoZoom: AutoZoomTrack? = nil, showWatermark: Bool = true, texts: [PlacedText] = [],
         decodeAllTracks: Bool = false) {
        self.timeRange = timeRange
        self.texts = texts
        self.layout = layout
        self.style = style
        self.captions = captions
        self.autoZoom = autoZoom
        self.showWatermark = showWatermark
        // Only draw the sources this layout uses.
        self.screenTrackID = layout.usesScreen ? screenTrackID : nil
        self.cameraTrackID = layout.usesCamera ? cameraTrackID : nil
        // In preview (`decodeAllTracks`), request every present video track so
        // switching layouts while paused never drops an unprimed decoder.
        let requestedTracks: [CMPersistentTrackID?] = decodeAllTracks
            ? [screenTrackID, cameraTrackID]
            : [self.screenTrackID, self.cameraTrackID]
        requiredSourceTrackIDs = requestedTracks.compactMap { $0 }.map { NSNumber(value: $0) }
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
        let options: [CIContextOption: Any] = [.cacheIntermediates: false, .name: "Gild"]
        if let device = MTLCreateSystemDefaultDevice() { return CIContext(mtlDevice: device, options: options) }
        return CIContext(options: options)
    }()
    static let outputColorSpace = CGColorSpace(name: CGColorSpace.itur_709) ?? CGColorSpaceCreateDeviceRGB()

    private static let defaultPhotoAccent: [Double] = [0.66, 0.33, 0.97]
    private static let cacheLock = NSLock()
    private static var sharedBackgroundImages: [BackgroundKey: CIImage] = [:]
    private static var sharedWatermarkImages: [WatermarkCacheKey: CIImage] = [:]
    private static var sharedPhotoCaptionAccents: [String: [Double]] = [:]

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

    private let queue = DispatchQueue(label: "dev.gild.compositor", qos: .userInitiated)
    private let generationLock = NSLock()
    private var generation: UInt64 = 0
    // Per-instance queue state.
    private var backdrops: [BackdropKey: CIImage] = [:]
    private var overlayShadows: [OverlayShadowKey: CIImage] = [:]
    private var captionImages: [CaptionCacheKey: CIImage] = [:]
    private var textImages: [TextCacheKey: CIImage] = [:]

    private static let watermarkSource: CIImage? = {
        let candidates: [URL?] = [
            Bundle.main.url(forResource: "Watermark", withExtension: "png"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("Resources/Watermark.png"),
        ]
        for case let url? in candidates {
            // Tag with outputColorSpace so the sRGB -> Rec.709 transfer mismatch
            // doesn't lift the dark pill or wash out the metallic gold.
            if let image = CIImage(contentsOf: url, options: [.colorSpace: outputColorSpace]) {
                return image
            }
        }
        return nil
    }()

    private struct BackdropKey: Hashable {
        var geometry: FrameGeometry
        var background: String
        var image: String?
    }

    private struct BackgroundKey: Hashable {
        var background: String
        var imagePath: String?
        var canvas: CGSize
    }

    private struct OverlayShadowKey: Hashable {
        var rect: CGRect
        var radius: CGFloat
        var canvas: CGSize
    }

    private struct TextCacheKey: Hashable {
        var text: String
        var size: Double
        var look: ClipText.Look
        var canvas: CGSize
    }

    private struct CaptionCacheKey: Hashable {
        var cue: CaptionCue
        var activeWordIndex: Int?
        var canvas: CGSize
        var overlayRect: CGRect?
        var accentR: Int
        var accentG: Int
        var accentB: Int
    }

    private struct WatermarkCacheKey: Hashable {
        var corner: BubbleCorner
        var margin: CGFloat
        var canvas: CGSize
    }

    private func currentGeneration() -> UInt64 {
        generationLock.lock()
        defer { generationLock.unlock() }
        return generation
    }

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {
        queue.sync {
            backdrops.removeAll()
            overlayShadows.removeAll()
            captionImages.removeAll()
            textImages.removeAll()
        }
    }

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        let gen = currentGeneration()
        queue.async { [self] in
            guard gen == currentGeneration() else {
                request.finishCancelledRequest()
                return
            }
            guard let instruction = request.videoCompositionInstruction as? FrameInstruction,
                  let output = request.renderContext.newPixelBuffer() else {
                request.finish(with: NSError(domain: "Gild", code: 1, userInfo: [NSLocalizedDescriptionKey: "No frame to draw"]))
                return
            }
            let image = frame(for: instruction, request: request)
            Self.context.render(image, to: output, bounds: CGRect(origin: .zero, size: request.renderContext.size),
                                colorSpace: Self.outputColorSpace)
            request.finish(withComposedVideoFrame: output)
        }
    }

    func cancelAllPendingVideoCompositionRequests() {
        generationLock.lock()
        generation &+= 1
        generationLock.unlock()
    }

    private func frame(for instruction: FrameInstruction, request: AVAsynchronousVideoCompositionRequest) -> CIImage {
        let canvas = request.renderContext.size
        let screenBuffer = instruction.screenTrackID.flatMap { request.sourceFrame(byTrackID: $0) }
        let cameraBuffer = instruction.cameraTrackID.flatMap { request.sourceFrame(byTrackID: $0) }
        let screenSize = screenBuffer.map { CGSize(width: CVPixelBufferGetWidth($0), height: CVPixelBufferGetHeight($0)) }
        let geometry = FrameGeometry(layout: instruction.layout, canvas: canvas, style: instruction.style, screenSize: screenSize)

        var image = backdrop(geometry, style: instruction.style)

        func drawScreen(over background: CIImage) -> CIImage {
            guard let rect = geometry.screenRect, let screenBuffer else { return background }
            let source = CIImage(cvPixelBuffer: screenBuffer)
            let fullExtent = source.extent
            guard fullExtent.width > 0 && fullExtent.height > 0 else { return background }
            var sourceRect = fullExtent
            if let zoom = instruction.autoZoom, !zoom.isEmpty {
                let z = zoom.state(at: request.compositionTime.seconds)
                if z.scale > 1.001 {
                    let cropW = fullExtent.width / z.scale
                    let cropH = fullExtent.height / z.scale
                    // Core Image Y=0 is bottom, cursor Y=0 is top.
                    let cx = fullExtent.minX + z.focusX * fullExtent.width
                    let cy = fullExtent.minY + (1.0 - z.focusY) * fullExtent.height
                    let cropX = min(max(cx - cropW / 2, fullExtent.minX), fullExtent.maxX - cropW)
                    let cropY = min(max(cy - cropH / 2, fullExtent.minY), fullExtent.maxY - cropH)
                    sourceRect = CGRect(x: cropX, y: cropY, width: cropW, height: cropH)
                }
            }
            guard sourceRect.width > 0 && sourceRect.height > 0 else { return background }
            let sx = rect.width / sourceRect.width
            let sy = rect.height / sourceRect.height
            let placed = Self.resampled(source, region: sourceRect, scaleX: sx, scaleY: sy)
                .transformed(by: CGAffineTransform(translationX: rect.minX - sourceRect.minX * sx,
                                                   y: rect.minY - sourceRect.minY * sy))
                .cropped(to: rect)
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

        let now = request.compositionTime.seconds
        for placed in instruction.texts where now >= placed.start && now < placed.end {
            // A short fade in and out instead of popping on and off.
            let fade = 0.2
            let opacity = min(1, placed.fadesIn ? (now - placed.start) / fade : 1,
                              placed.fadesOut ? (placed.end - now) / fade : 1)
            guard opacity > 0.01, let drawn = textImage(for: placed.text, canvas: canvas) else { continue }
            let w = drawn.extent.width, h = drawn.extent.height
            // Centered on (x, y), kept inside the frame.
            let originX = min(max(0, placed.text.x * canvas.width - w / 2), max(0, canvas.width - w))
            let originY = min(max(0, (1 - placed.text.y) * canvas.height - h / 2), max(0, canvas.height - h))
            var positioned = drawn.transformed(by: CGAffineTransform(translationX: originX.rounded(), y: originY.rounded()))
            if opacity < 1 {
                // The filter works on unpremultiplied color: scaling alpha alone fades evenly.
                positioned = positioned.applyingFilter("CIColorMatrix", parameters: [
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: opacity),
                ])
            }
            image = positioned.composited(over: image)
        }

        if instruction.showWatermark,
           let mark = watermarkImage(corner: instruction.style.watermarkCorner,
                                     margin: CGFloat(instruction.style.watermarkMargin),
                                     canvas: canvas) {
            image = mark.composited(over: image)
        }

        if !instruction.captions.isEmpty {
            let t = request.compositionTime.seconds
            if let cue = Self.cue(at: t, in: instruction.captions) {
                let activeIndex = cue.words.lastIndex { $0.start <= t }
                let accent = Self.captionAccent(for: instruction.style)
                let caption = captionImage(for: cue, activeWordIndex: activeIndex, accent: accent, geometry: geometry)
                image = caption.composited(over: image)
            }
        }

        return image.cropped(to: CGRect(origin: .zero, size: canvas))
    }

    /// `source` scaled to cover `rect` (center crop), optionally mirrored left-right.
    static func fill(_ source: CIImage, into rect: CGRect, mirrored: Bool) -> CIImage {
        let extent = source.extent
        guard extent.width > 0 && extent.height > 0, !extent.isInfinite else {
            return CIImage(color: .black).cropped(to: rect)
        }
        let scale = max(rect.width / extent.width, rect.height / extent.height)
        var placed = resampled(source, region: extent, scaleX: scale, scaleY: scale)
            .transformed(by: CGAffineTransform(translationX: rect.midX - extent.midX * scale,
                                               y: rect.midY - extent.midY * scale))
        if mirrored {
            placed = placed.transformed(by: CGAffineTransform(translationX: -rect.midX, y: 0)
                .concatenating(CGAffineTransform(scaleX: -1, y: 1))
                .concatenating(CGAffineTransform(translationX: rect.midX, y: 0)))
        }
        return placed.cropped(to: rect)
    }

    /// `region` of `image` scaled by (`sx`, `sy`) around the origin. Any
    /// shrinking goes through a Lanczos filter, which blends every
    /// source pixel that lands in an output pixel; plain bilinear sampling
    /// skips most of them, so small text and fine detail turn jagged and
    /// shimmer as they move (a 3456-pixel Retina capture in a 1080p frame).
    static func resampled(_ image: CIImage, region: CGRect, scaleX sx: CGFloat, scaleY sy: CGFloat) -> CIImage {
        let clamped = image.clampedToExtent()
        // Switching filters at exactly 1x (where both look the same) keeps an
        // auto-zoom that passes through it free of a sharpness jump.
        guard min(sx, sy) < 0.999 else {
            return clamped.samplingLinear().transformed(by: CGAffineTransform(scaleX: sx, y: sy))
        }
        // The filter needs a finite input; a few output pixels of margin
        // keep its kernel from seeing a hard edge.
        let margin = ceil(4 / min(sx, sy))
        return clamped.cropped(to: region.insetBy(dx: -margin, dy: -margin))
            .applyingFilter("CILanczosScaleTransform", parameters: [
                kCIInputScaleKey: sy,
                kCIInputAspectRatioKey: sx / sy,
            ])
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

    private func cachedBackground(_ style: VideoStyle, size: CGSize) -> CIImage {
        let key = BackgroundKey(background: style.background, imagePath: style.backgroundImagePath, canvas: size)
        Self.cacheLock.lock()
        if let cached = Self.sharedBackgroundImages[key] {
            Self.cacheLock.unlock()
            return cached
        }
        Self.cacheLock.unlock()

        let raw = Self.background(style, size: size)
        let rendered = Self.renderToBuffer(raw, size: size) ?? raw

        Self.cacheLock.lock()
        if Self.sharedBackgroundImages.count >= 4 {
            Self.sharedBackgroundImages.removeAll(keepingCapacity: true)
        }
        Self.sharedBackgroundImages[key] = rendered
        Self.cacheLock.unlock()
        return rendered
    }

    /// Background plus base-layer shadows, drawn once into a GPU-backed buffer
    /// so frames only reference it. Floating overlay shadows are drawn later,
    /// right before the overlay itself.
    private func backdrop(_ geometry: FrameGeometry, style: VideoStyle) -> CIImage {
        let canvas = CGRect(origin: .zero, size: geometry.canvas)
        guard geometry.showsBackground else {
            return CIImage(color: .black).cropped(to: canvas)
        }
        let key = BackdropKey(geometry: geometry, background: style.background, image: style.backgroundImagePath)
        if let cached = backdrops[key] { return cached }
        var image = cachedBackground(style, size: geometry.canvas)
        if geometry.shadow {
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
        if backdrops.count >= 8 { backdrops.removeAll(keepingCapacity: true) }
        backdrops[key] = rendered
        return rendered
    }

    private static func renderToBuffer(_ image: CIImage, size: CGSize) -> CIImage? {
        var buffer: CVPixelBuffer?
        let attributes: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
                                         kCVPixelBufferMetalCompatibilityKey as String: true]
        CVPixelBufferCreate(nil, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA, attributes as CFDictionary, &buffer)
        guard let buffer else { return nil }
        let space = Self.outputColorSpace
        context.render(image, to: buffer, bounds: CGRect(origin: .zero, size: size), colorSpace: space)
        return CIImage(cvPixelBuffer: buffer, options: [.colorSpace: space])
    }

    /// Loads a custom background photo downsampled to max 2560 px (applying EXIF
    /// orientation), converts wide-gamut color spaces into sRGB, and tags the
    /// resulting bitmap with `outputColorSpace` so Rec.709 output stays rich.
    private static func loadNormalizedPhoto(at path: String) -> CIImage? {
        let url = URL(fileURLWithPath: path)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2560,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let rawCG = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary)
            ?? CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        let w = rawCG.width
        let h = rawCG.height
        guard w > 0, h > 0 else { return nil }
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: srgb,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return CIImage(cgImage: rawCG, options: [.colorSpace: outputColorSpace])
        }
        ctx.draw(rawCG, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let normalized = ctx.makeImage() else {
            return CIImage(cgImage: rawCG, options: [.colorSpace: outputColorSpace])
        }
        return CIImage(cgImage: normalized, options: [.colorSpace: outputColorSpace])
    }

    /// The style's background filling `size`: an image (center-cropped), a
    /// gradient from top-left to bottom-right, or a solid color.
    static func background(_ style: VideoStyle, size: CGSize) -> CIImage {
        let rect = CGRect(origin: .zero, size: size)
        if let path = style.backgroundImagePath,
           let source = loadNormalizedPhoto(at: path) {
            return fill(source, into: rect, mirrored: false)
        }
        let preset = BackgroundPreset.named(style.background)
        let space = Self.outputColorSpace
        func color(_ c: [Double]) -> CIColor {
            CIColor(red: c[0], green: c[1], blue: c[2], alpha: 1, colorSpace: space)
                ?? CIColor(red: c[0], green: c[1], blue: c[2], alpha: 1)
        }
        if preset.from == preset.to { return CIImage(color: color(preset.from)).cropped(to: rect) }
        let gradient = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: size.height),
            "inputPoint1": CIVector(x: size.width, y: 0),
            "inputColor0": color(preset.from),
            "inputColor1": color(preset.to),
        ])?.outputImage ?? CIImage(color: color(preset.from))
        return gradient.cropped(to: rect)
    }

    /// Resolves the caption active-word highlight color for `style` (preset
    /// accent or harmonized photo accent).
    private static func captionAccent(for style: VideoStyle) -> [Double] {
        guard let path = style.backgroundImagePath else {
            return BackgroundPreset.named(style.background).captionAccent
        }
        cacheLock.lock()
        if let cached = sharedPhotoCaptionAccents[path] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        let accent = extractPhotoAccent(at: path) ?? defaultPhotoAccent

        cacheLock.lock()
        if sharedPhotoCaptionAccents.count >= 8 {
            sharedPhotoCaptionAccents.removeAll(keepingCapacity: true)
        }
        sharedPhotoCaptionAccents[path] = accent
        cacheLock.unlock()
        return accent
    }

    private static func extractPhotoAccent(at path: String) -> [Double]? {
        guard let photo = loadNormalizedPhoto(at: path),
              photo.extent.width > 0, photo.extent.height > 0,
              let avg = CIFilter(name: "CIAreaAverage", parameters: [
                  kCIInputImageKey: photo,
                  kCIInputExtentKey: CIVector(cgRect: photo.extent),
              ])?.outputImage else {
            return nil
        }
        var pixel = [UInt8](repeating: 0, count: 4)
        context.render(
            avg,
            toBitmap: &pixel,
            rowBytes: 4,
            bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
            format: .RGBA8,
            colorSpace: outputColorSpace
        )
        let r = Double(pixel[0]) / 255.0
        let g = Double(pixel[1]) / 255.0
        let b = Double(pixel[2]) / 255.0
        let maxC = max(r, g, b)
        let minC = min(r, g, b)
        let delta = maxC - minC
        let sat = maxC > 0 ? delta / maxC : 0
        guard delta >= 0.06, sat >= 0.10 else { return nil }

        var hue: Double
        if maxC == r {
            hue = ((g - b) / delta).truncatingRemainder(dividingBy: 6)
        } else if maxC == g {
            hue = (b - r) / delta + 2
        } else {
            hue = (r - g) / delta + 4
        }
        hue /= 6.0
        if hue < 0 { hue += 1.0 }

        // Keep deep blues bright enough to read cleanly on the dark caption pill.
        let isDeepBlue = hue >= 0.58 && hue <= 0.72
        let targetS = isDeepBlue ? min(max(sat * 1.15, 0.52), 0.65) : min(max(sat * 1.25, 0.58), 0.78)
        let targetV = isDeepBlue ? 0.98 : 0.94
        return hsvToRGB(h: hue, s: targetS, v: targetV)
    }

    private static func hsvToRGB(h: Double, s: Double, v: Double) -> [Double] {
        let sector = Int(floor(h * 6.0))
        let f = h * 6.0 - Double(sector)
        let p = v * (1.0 - s)
        let q = v * (1.0 - f * s)
        let t = v * (1.0 - (1.0 - f) * s)
        switch sector % 6 {
        case 0: return [v, t, p]
        case 1: return [q, v, p]
        case 2: return [p, v, t]
        case 3: return [p, q, v]
        case 4: return [t, p, v]
        default: return [v, p, q]
        }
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
            } else if time >= cue.end {
                low = mid + 1
            } else {
                return cue
            }
        }
        return nil
    }

    private static func makeCaptionFont(size: CGFloat) -> CTFont {
        let baseFont = CTFontCreateUIFontForLanguage(.system, size, nil)
            ?? CTFontCreateWithName("HelveticaNeue-Bold" as CFString, size, nil)
        let baseDesc = CTFontCopyFontDescriptor(baseFont)
        let boldDesc = CTFontDescriptorCreateCopyWithSymbolicTraits(baseDesc, .boldTrait, .boldTrait) ?? baseDesc
        // Rounded design of the system font (the CoreText trait behind
        // NSFontDescriptor.SystemDesign.rounded), bold; plain bold if unavailable.
        let roundedTraits: [CFString: Any] = [
            "NSCTFontUIFontDesignTrait" as CFString: "NSCTFontUIFontDesignRounded",
            kCTFontSymbolicTrait: CTFontSymbolicTraits.boldTrait.rawValue,
            kCTFontWeightTrait: 0.4,
        ]
        let roundedDesc = CTFontDescriptorCreateCopyWithAttributes(baseDesc, [kCTFontTraitsAttribute: roundedTraits] as CFDictionary)
        let rounded = CTFontCreateWithFontDescriptor(roundedDesc, size, nil)
        if CTFontGetSymbolicTraits(rounded).contains(.boldTrait) { return rounded }
        return CTFontCreateWithFontDescriptor(boldDesc, size, nil)
    }

    private func captionImage(for cue: CaptionCue, activeWordIndex: Int?, accent: [Double], geometry: FrameGeometry) -> CIImage {
        let canvas = geometry.canvas
        let overlayRect: CGRect? = geometry.hasFloatingOverlay
            ? (geometry.cameraOnTop ? geometry.cameraRect : geometry.screenRect)
            : nil
        let aR = max(0, min(255, Int((accent[0] * 255).rounded())))
        let aG = max(0, min(255, Int((accent[1] * 255).rounded())))
        let aB = max(0, min(255, Int((accent[2] * 255).rounded())))
        let key = CaptionCacheKey(
            cue: cue,
            activeWordIndex: activeWordIndex,
            canvas: canvas,
            overlayRect: overlayRect,
            accentR: aR,
            accentG: aG,
            accentB: aB
        )
        if let cached = captionImages[key] { return cached }

        let k = canvas.height / 1080
        let fontSize = 36 * k
        let font = Self.makeCaptionFont(size: fontSize)

        var alignment = CTTextAlignment.center
        var lineBreak = CTLineBreakMode.byWordWrapping
        let paragraph: CTParagraphStyle = withUnsafePointer(to: &alignment) { alignPtr in
            withUnsafePointer(to: &lineBreak) { breakPtr in
                let settings = [
                    CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: alignPtr),
                    CTParagraphStyleSetting(spec: .lineBreakMode, valueSize: MemoryLayout<CTLineBreakMode>.size, value: breakPtr),
                ]
                return CTParagraphStyleCreate(settings, settings.count)
            }
        }

        let space = Self.outputColorSpace
        let normalColor = CGColor(colorSpace: space, components: [1.0, 1.0, 1.0, 0.92])!
        let activeColor = CGColor(colorSpace: space, components: [CGFloat(accent[0]), CGFloat(accent[1]), CGFloat(accent[2]), 1.0])!

        let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
        let colorKey = NSAttributedString.Key(kCTForegroundColorAttributeName as String)
        let paragraphKey = NSAttributedString.Key(kCTParagraphStyleAttributeName as String)

        let attributed = NSMutableAttributedString()
        for (index, word) in cue.words.enumerated() {
            if index > 0 {
                attributed.append(NSAttributedString(string: " ", attributes: [
                    fontKey: font,
                    colorKey: normalColor,
                    paragraphKey: paragraph,
                ]))
            }
            let color = (index == activeWordIndex) ? activeColor : normalColor
            attributed.append(NSAttributedString(string: word.text, attributes: [
                fontKey: font,
                colorKey: color,
                paragraphKey: paragraph,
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
        var pillX = ((canvas.width - pillWidth) / 2).rounded()
        var pillY = bottomMargin

        if let overlayRect {
            let avoidRect = overlayRect.insetBy(dx: -16 * k, dy: -16 * k)
            let defaultRect = CGRect(x: pillX, y: pillY, width: pillWidth, height: pillHeight)
            if defaultRect.intersects(avoidRect) {
                let edgeMargin = (36 * k).rounded()
                let overlayOnRight = overlayRect.midX >= canvas.width / 2
                let openMinX = overlayOnRight ? edgeMargin : avoidRect.maxX
                let openMaxX = overlayOnRight ? avoidRect.minX : canvas.width - edgeMargin
                let openWidth = openMaxX - openMinX
                if pillWidth <= openWidth {
                    pillX = (openMinX + (openWidth - pillWidth) / 2).rounded()
                } else {
                    pillY = min(avoidRect.maxY.rounded(), max(bottomMargin, (canvas.height - pillHeight - edgeMargin).rounded()))
                }
            }
        }

        let pixelWidth = max(1, Int(ceil(pillWidth)))
        let pixelHeight = max(1, Int(ceil(pillHeight)))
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
        let ciImage = CIImage(cgImage: cgImage, options: [.colorSpace: space])
            .transformed(by: CGAffineTransform(translationX: pillX, y: pillY))
        if captionImages.count > 48 { captionImages.removeAll(keepingCapacity: true) }
        captionImages[key] = ciImage
        return ciImage
    }

    // MARK: Text

    /// `text` drawn at the origin (transparent around it), from a cache.
    private func textImage(for text: ClipText, canvas: CGSize) -> CIImage? {
        let content = text.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else { return nil }
        let key = TextCacheKey(text: content, size: text.size, look: text.look, canvas: canvas)
        if let cached = textImages[key] { return cached }

        let k = canvas.height / 1080
        let space = Self.outputColorSpace
        let font = Self.makeCaptionFont(size: text.size * k)
        var alignment = CTTextAlignment.center
        let paragraph: CTParagraphStyle = withUnsafePointer(to: &alignment) {
            var setting = CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: $0)
            return CTParagraphStyleCreate(&setting, 1)
        }
        let textColor = text.look == .light
            ? CGColor(colorSpace: space, components: [0.08, 0.08, 0.09, 1])!
            : CGColor(colorSpace: space, components: [1, 1, 1, 1])!
        let attributed = NSAttributedString(string: content, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): textColor,
            NSAttributedString.Key(kCTParagraphStyleAttributeName as String): paragraph,
        ])
        let framesetter = CTFramesetterCreateWithAttributedString(attributed as CFAttributedString)
        let measured = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter, CFRange(location: 0, length: attributed.length), nil,
            CGSize(width: canvas.width * 0.9, height: canvas.height), nil)
        let textWidth = ceil(measured.width) + 4
        let textHeight = ceil(measured.height) + 2
        // Room for the box (or the shadow's blur) around the letters.
        let padX = (text.look == .shadow ? 24 : 0.45 * text.size) * k
        let padY = (text.look == .shadow ? 24 : 0.25 * text.size) * k
        let width = Int(ceil(textWidth + padX * 2)), height = Int(ceil(textHeight + padY * 2))
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setShouldSmoothFonts(true)
        switch text.look {
        case .shadow:
            ctx.setShadow(offset: CGSize(width: 0, height: -3 * k), blur: 14 * k,
                          color: CGColor(colorSpace: space, components: [0, 0, 0, 0.75])!)
        case .box, .light:
            let radius = min(0.3 * text.size * k, CGFloat(height) / 2)
            ctx.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: width, height: height),
                               cornerWidth: radius, cornerHeight: radius, transform: nil))
            ctx.setFillColor(text.look == .light
                ? CGColor(colorSpace: space, components: [1, 1, 1, 0.94])!
                : CGColor(colorSpace: space, components: [0, 0, 0, 0.74])!)
            ctx.fillPath()
        }
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: attributed.length),
                                             CGPath(rect: CGRect(x: padX, y: padY, width: textWidth, height: textHeight), transform: nil), nil)
        CTFrameDraw(frame, ctx)
        guard let cgImage = ctx.makeImage() else { return nil }
        let image = CIImage(cgImage: cgImage, options: [.colorSpace: space])
        if textImages.count > 32 { textImages.removeAll(keepingCapacity: true) }
        textImages[key] = image
        return image
    }

    // MARK: Watermark

    private func watermarkImage(corner: BubbleCorner, margin: CGFloat, canvas: CGSize) -> CIImage? {
        let clampedMargin = max(0, margin).rounded()
        let key = WatermarkCacheKey(corner: corner, margin: clampedMargin, canvas: canvas)
        Self.cacheLock.lock()
        if let cached = Self.sharedWatermarkImages[key] {
            Self.cacheLock.unlock()
            return cached
        }
        Self.cacheLock.unlock()

        guard let source = Self.watermarkSource, source.extent.height > 0 else { return nil }

        let k = canvas.height / 1080
        let targetHeight = max(14, (30 * k).rounded())  // ~2.8% of the frame height
        let scale = targetHeight / source.extent.height
        let scaledRaw = source.applyingFilter("CILanczosScaleTransform", parameters: [
            kCIInputScaleKey: scale,
            kCIInputAspectRatioKey: 1.0,
        ])
        let badge = scaledRaw.transformed(by: CGAffineTransform(
            translationX: -scaledRaw.extent.minX,
            y: -scaledRaw.extent.minY
        ))
        let targetWidth = badge.extent.width
        let actualHeight = badge.extent.height

        let shadowPad = max(8, (14 * k).rounded())
        let localSize = CGSize(
            width: ceil(targetWidth + shadowPad * 2),
            height: ceil(actualHeight + shadowPad * 2)
        )
        let localRect = CGRect(origin: .zero, size: localSize)
        let clear = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0)).cropped(to: localRect)
        let badgeInLocal = badge.transformed(by: CGAffineTransform(translationX: shadowPad, y: shadowPad))
        let shadow = badgeInLocal
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0.40),
            ])
            .composited(over: clear)
            .applyingGaussianBlur(sigma: 3.5 * k)
            .transformed(by: CGAffineTransform(translationX: 0, y: -1.5 * k))
            .cropped(to: localRect)

        let combined = badgeInLocal.composited(over: shadow).cropped(to: localRect)
        let rendered = Self.renderToBuffer(combined, size: localSize) ?? combined

        let m = (clampedMargin * k).rounded()
        let x = (corner == .topLeft || corner == .bottomLeft)
            ? m - shadowPad
            : canvas.width - m - targetWidth - shadowPad
        let y = (corner == .bottomLeft || corner == .bottomRight)
            ? m - shadowPad
            : canvas.height - m - actualHeight - shadowPad

        let result = rendered.transformed(by: CGAffineTransform(translationX: x.rounded(), y: y.rounded()))
        Self.cacheLock.lock()
        if Self.sharedWatermarkImages.count >= 16 {
            Self.sharedWatermarkImages.removeAll(keepingCapacity: true)
        }
        Self.sharedWatermarkImages[key] = result
        Self.cacheLock.unlock()
        return result
    }
}
