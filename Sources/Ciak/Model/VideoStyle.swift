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
struct BackgroundPreset: Identifiable {
    let id: String
    let title: String
    let from: [Double]
    let to: [Double]

    static let all: [BackgroundPreset] = [
        BackgroundPreset(id: "dusk", title: "Dusk", from: [0.26, 0.20, 0.55], to: [0.86, 0.36, 0.50]),
        BackgroundPreset(id: "ocean", title: "Ocean", from: [0.05, 0.30, 0.55], to: [0.20, 0.72, 0.70]),
        BackgroundPreset(id: "sunset", title: "Sunset", from: [0.98, 0.55, 0.30], to: [0.90, 0.28, 0.45]),
        BackgroundPreset(id: "forest", title: "Forest", from: [0.10, 0.35, 0.28], to: [0.55, 0.75, 0.42]),
        BackgroundPreset(id: "graphite", title: "Graphite", from: [0.24, 0.25, 0.28], to: [0.06, 0.06, 0.08]),
        BackgroundPreset(id: "black", title: "Black", from: [0, 0, 0], to: [0, 0, 0]),
        BackgroundPreset(id: "white", title: "White", from: [0.96, 0.96, 0.96], to: [0.96, 0.96, 0.96]),
        BackgroundPreset(id: "sand", title: "Sand", from: [0.91, 0.86, 0.78], to: [0.91, 0.86, 0.78]),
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
    var mirrorCamera: Bool = true
    var captionsEnabled: Bool = false
    var autoZoomEnabled: Bool = true
    var autoZoomStrength: AutoZoomStrength = .medium
    var autoZoomBehavior: AutoZoomBehavior = .steady
    var microphoneVolume: Double = 1
    var systemVolume: Double = 1

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = VideoStyle()
        layout = try c.decodeIfPresent(ClipLayout.self, forKey: .layout) ?? d.layout
        background = try c.decodeIfPresent(String.self, forKey: .background) ?? d.background
        backgroundImagePath = try c.decodeIfPresent(String.self, forKey: .backgroundImagePath)
        padding = try c.decodeIfPresent(Double.self, forKey: .padding) ?? d.padding
        cornerRadius = try c.decodeIfPresent(Double.self, forKey: .cornerRadius) ?? d.cornerRadius
        shadow = try c.decodeIfPresent(Bool.self, forKey: .shadow) ?? d.shadow
        bubbleCorner = try c.decodeIfPresent(BubbleCorner.self, forKey: .bubbleCorner) ?? d.bubbleCorner
        bubbleSize = try c.decodeIfPresent(Double.self, forKey: .bubbleSize) ?? d.bubbleSize
        mirrorCamera = try c.decodeIfPresent(Bool.self, forKey: .mirrorCamera) ?? d.mirrorCamera
        captionsEnabled = try c.decodeIfPresent(Bool.self, forKey: .captionsEnabled) ?? d.captionsEnabled
        autoZoomEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoZoomEnabled) ?? d.autoZoomEnabled
        autoZoomStrength = try c.decodeIfPresent(AutoZoomStrength.self, forKey: .autoZoomStrength) ?? d.autoZoomStrength
        autoZoomBehavior = try c.decodeIfPresent(AutoZoomBehavior.self, forKey: .autoZoomBehavior) ?? d.autoZoomBehavior
        microphoneVolume = try c.decodeIfPresent(Double.self, forKey: .microphoneVolume) ?? d.microphoneVolume
        systemVolume = try c.decodeIfPresent(Double.self, forKey: .systemVolume) ?? d.systemVolume
    }

    /// The style new projects start with: the last one used.
    static var lastUsed: VideoStyle {
        get {
            UserDefaults.standard.data(forKey: "lastStyle").flatMap { try? JSONDecoder().decode(VideoStyle.self, from: $0) }
                ?? VideoStyle()
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: "lastStyle") }
    }
}
