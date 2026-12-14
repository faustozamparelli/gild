import CoreGraphics
import Foundation

/// How much auto-zoom scales into the cursor region.
enum AutoZoomStrength: String, Codable, CaseIterable, Identifiable, Sendable {
    case subtle
    case medium
    case strong

    var id: String { rawValue }

    var title: String {
        switch self {
        case .subtle: "Subtle"
        case .medium: "Medium"
        case .strong: "Strong"
        }
    }

    var maxScale: CGFloat {
        switch self {
        case .subtle: 1.35
        case .medium: 1.65
        case .strong: 2.0
        }
    }
}

/// How auto-zoom moves the frame while zoomed in.
enum AutoZoomBehavior: String, Codable, CaseIterable, Identifiable, Sendable {
    case steady
    case follow

    var id: String { rawValue }

    var title: String {
        switch self {
        case .steady: "Steady"
        case .follow: "Follow"
        }
    }
}

/// Corner of the canvas holding the camera bubble.
enum BubbleCorner: String, Codable, CaseIterable, Identifiable {
    case topLeft, topRight, bottomLeft, bottomRight

    var id: String { rawValue }
}

/// A built-in background: a diagonal gradient (two colors) or a solid color
/// (both colors equal). Colors are sRGB 0...1.
struct BackgroundPreset: Identifiable, Sendable {
    let id: String
    let title: String
    let from: [Double]
    let to: [Double]
    let captionAccent: [Double]

    static let all: [BackgroundPreset] = [
        BackgroundPreset(id: "dusk", title: "Dark Violet", from: [0.11, 0.06, 0.21], to: [0.30, 0.11, 0.48], captionAccent: [0.66, 0.33, 0.97]),
        BackgroundPreset(id: "plum", title: "Velvet Plum", from: [0.12, 0.05, 0.18], to: [0.43, 0.12, 0.35], captionAccent: [0.85, 0.27, 0.72]),
        BackgroundPreset(id: "midnight", title: "Midnight Blue", from: [0.04, 0.07, 0.18], to: [0.11, 0.31, 0.85], captionAccent: [0.38, 0.65, 0.98]),
        BackgroundPreset(id: "ocean", title: "Deep Ocean", from: [0.03, 0.13, 0.20], to: [0.05, 0.45, 0.56], captionAccent: [0.22, 0.74, 0.97]),
        BackgroundPreset(id: "arctic", title: "Glacier", from: [0.05, 0.18, 0.34], to: [0.02, 0.71, 0.83], captionAccent: [0.13, 0.83, 0.93]),
        BackgroundPreset(id: "emerald", title: "Deep Emerald", from: [0.02, 0.14, 0.11], to: [0.08, 0.50, 0.24], captionAccent: [0.20, 0.83, 0.60]),
        BackgroundPreset(id: "aurora", title: "Aurora", from: [0.02, 0.18, 0.18], to: [0.06, 0.73, 0.51], captionAccent: [0.18, 0.83, 0.75]),
        BackgroundPreset(id: "crimson", title: "Crimson", from: [0.17, 0.03, 0.07], to: [0.73, 0.11, 0.11], captionAccent: [0.97, 0.44, 0.44]),
        BackgroundPreset(id: "rose", title: "Dark Rose", from: [0.16, 0.04, 0.12], to: [0.86, 0.15, 0.47], captionAccent: [0.96, 0.45, 0.71]),
        BackgroundPreset(id: "ember", title: "Ember", from: [0.18, 0.05, 0.04], to: [0.92, 0.35, 0.05], captionAccent: [0.98, 0.57, 0.24]),
        BackgroundPreset(id: "sunset", title: "Sunset", from: [0.23, 0.06, 0.18], to: [0.98, 0.45, 0.09], captionAccent: [0.98, 0.57, 0.24]),
        BackgroundPreset(id: "gold", title: "Gild Gold", from: [0.15, 0.10, 0.02], to: [0.85, 0.47, 0.02], captionAccent: [0.98, 0.75, 0.14]),
        BackgroundPreset(id: "solar", title: "Solar", from: [0.26, 0.13, 0.02], to: [0.92, 0.70, 0.03], captionAccent: [0.98, 0.80, 0.08]),
        BackgroundPreset(id: "black", title: "Black", from: [0, 0, 0], to: [0, 0, 0], captionAccent: [0.66, 0.33, 0.97]),
        BackgroundPreset(id: "graphite", title: "Slate Gray", from: [0.12, 0.13, 0.15], to: [0.12, 0.13, 0.15], captionAccent: [0.66, 0.33, 0.97]),
        BackgroundPreset(id: "white", title: "White", from: [0.97, 0.97, 0.97], to: [0.97, 0.97, 0.97], captionAccent: [0.66, 0.33, 0.97]),
    ]

    static func named(_ id: String) -> BackgroundPreset { all.first { $0.id == id } ?? all[0] }
}

/// How the edited video looks; one per project. Lengths are pixels of the
/// 1920x1080 canvas (scaled for smaller previews).
struct VideoStyle: Codable, Hashable {
    /// Layout of clips without their own override.
    var layout: ClipLayout = .screenWithFace
    /// A `BackgroundPreset` id, unused when `backgroundImagePath` is set.
    var background = "dusk"
    /// Absolute path of a chosen background image (filled, center-cropped).
    var backgroundImagePath: String?
    /// Space between the canvas edge and the screen.
    var padding: Double = 72
    var cornerRadius: Double = 18
    var shadow = true
    var bubbleCorner: BubbleCorner = .bottomRight
    /// Bubble diameter as a fraction of the canvas height.
    var bubbleSize: Double = 0.28
    /// Distance of the camera bubble/card (or the screen PiP) from the canvas edges.
    var cameraMargin: Double = 36
    var mirrorCamera: Bool = true
    /// Side by side and Split 50/50: camera on the left, screen on the right.
    var swapSides: Bool = false
    var captionsEnabled: Bool = false
    var autoZoomEnabled: Bool = true
    var autoZoomStrength: AutoZoomStrength = .medium
    var autoZoomBehavior: AutoZoomBehavior = .steady
    var microphoneVolume: Double = 1
    var systemVolume: Double = 1
    /// Project-wide off switches; the volumes are kept for turning back on.
    var microphoneMuted = false
    var systemMuted = false
    /// Default playback speed applied to newly recorded clips.
    var defaultSpeed: Double = 1
    /// Corner watermark. Only turnable off once a €5 license key is activated.
    var watermarkEnabled: Bool = true
    var watermarkCorner: BubbleCorner = .bottomLeft
    /// Distance of the watermark from the canvas edges (pixels on a 1920x1080 canvas).
    var watermarkMargin: Double = 24

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = VideoStyle()
        layout = (try? c.decodeIfPresent(ClipLayout.self, forKey: .layout)) ?? d.layout
        background = (try? c.decodeIfPresent(String.self, forKey: .background)) ?? d.background
        backgroundImagePath = ((try? c.decodeIfPresent(String.self, forKey: .backgroundImagePath)) ?? nil).map(ProjectStore.migratedPath)
        padding = Self.clamped(try? c.decodeIfPresent(Double.self, forKey: .padding), default: d.padding, to: 0...300)
        cornerRadius = Self.clamped(try? c.decodeIfPresent(Double.self, forKey: .cornerRadius), default: d.cornerRadius, to: 0...120)
        shadow = (try? c.decodeIfPresent(Bool.self, forKey: .shadow)) ?? d.shadow
        bubbleCorner = (try? c.decodeIfPresent(BubbleCorner.self, forKey: .bubbleCorner)) ?? d.bubbleCorner
        bubbleSize = Self.clamped(try? c.decodeIfPresent(Double.self, forKey: .bubbleSize), default: d.bubbleSize, to: 0.1...0.6)
        cameraMargin = Self.clamped(try? c.decodeIfPresent(Double.self, forKey: .cameraMargin), default: d.cameraMargin, to: 0...200)
        mirrorCamera = (try? c.decodeIfPresent(Bool.self, forKey: .mirrorCamera)) ?? d.mirrorCamera
        // Styles saved with the former "Face + screen" layout open swapped.
        let legacySwap = (try? c.decodeIfPresent(String.self, forKey: .layout)) == ClipLayout.legacySideBySideReversed
        swapSides = (try? c.decodeIfPresent(Bool.self, forKey: .swapSides)) ?? legacySwap
        captionsEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .captionsEnabled)) ?? d.captionsEnabled
        autoZoomEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .autoZoomEnabled)) ?? d.autoZoomEnabled
        autoZoomStrength = (try? c.decodeIfPresent(AutoZoomStrength.self, forKey: .autoZoomStrength)) ?? d.autoZoomStrength
        autoZoomBehavior = (try? c.decodeIfPresent(AutoZoomBehavior.self, forKey: .autoZoomBehavior)) ?? d.autoZoomBehavior
        microphoneVolume = Self.clamped(try? c.decodeIfPresent(Double.self, forKey: .microphoneVolume), default: d.microphoneVolume, to: 0...2)
        systemVolume = Self.clamped(try? c.decodeIfPresent(Double.self, forKey: .systemVolume), default: d.systemVolume, to: 0...2)
        microphoneMuted = (try? c.decodeIfPresent(Bool.self, forKey: .microphoneMuted)) ?? false
        systemMuted = (try? c.decodeIfPresent(Bool.self, forKey: .systemMuted)) ?? false
        defaultSpeed = Self.clamped(try? c.decodeIfPresent(Double.self, forKey: .defaultSpeed), default: d.defaultSpeed, to: 0.25...4.0)
        watermarkEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .watermarkEnabled)) ?? d.watermarkEnabled
        watermarkCorner = (try? c.decodeIfPresent(BubbleCorner.self, forKey: .watermarkCorner)) ?? d.watermarkCorner
        watermarkMargin = Self.clamped(try? c.decodeIfPresent(Double.self, forKey: .watermarkMargin), default: d.watermarkMargin, to: 0...200)
    }

    private static func clamped(_ value: Double?, default fallback: Double, to range: ClosedRange<Double>) -> Double {
        guard let value, value.isFinite else { return fallback }
        return min(max(value, range.lowerBound), range.upperBound)
    }

    /// The same style with every Look setting (layout, background, padding,
    /// corners, shadow, camera size, position, padding, flip, swap) back to
    /// Gild's defaults; audio, captions, speed and watermark are kept.
    var withDefaultLook: VideoStyle {
        let d = VideoStyle()
        var s = self
        s.layout = d.layout
        s.background = d.background
        s.backgroundImagePath = d.backgroundImagePath
        s.padding = d.padding
        s.cornerRadius = d.cornerRadius
        s.shadow = d.shadow
        s.bubbleCorner = d.bubbleCorner
        s.bubbleSize = d.bubbleSize
        s.cameraMargin = d.cameraMargin
        s.mirrorCamera = d.mirrorCamera
        s.swapSides = d.swapSides
        return s
    }

    /// The style a new project starts from: the last one used, but with sound
    /// on, so switching audio off in one project never mutes the next.
    var forNewProject: VideoStyle {
        var s = self
        s.microphoneMuted = false
        s.systemMuted = false
        return s
    }

    /// UserDefaults key of `lastUsed` (JSON).
    static let lastUsedKey = "lastStyle"

    /// The style new projects start with: the last one used.
    static var lastUsed: VideoStyle {
        get {
            UserDefaults.standard.data(forKey: lastUsedKey).flatMap { try? JSONDecoder().decode(VideoStyle.self, from: $0) }
                ?? VideoStyle()
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: lastUsedKey) }
    }
}
