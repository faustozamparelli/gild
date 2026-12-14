import AppKit
import AVFoundation
import ScreenCaptureKit

/// A display or window the user can record.
struct ScreenChoice: Identifiable, Hashable {
    let id: String
    let title: String
}

/// A rectangle of one display chosen by dragging over the screen. Recorded
/// like a display capture cropped to `rect`.
struct CaptureArea: Codable, Equatable, Sendable {
    static let choiceID = "area"
    private static let defaultsKey = "gild.captureArea"
    /// Smallest side, in points, of an area worth recording.
    static let minimumSide: CGFloat = 64

    var displayID: CGDirectDisplayID
    /// Display-local points, top-left origin (ScreenCaptureKit's `sourceRect`).
    var rect: CGRect

    var title: String { "Area (\(Int(rect.width))x\(Int(rect.height)))" }

    static func load() -> CaptureArea? {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey) else { return nil }
        return try? JSONDecoder().decode(CaptureArea.self, from: data)
    }

    func save() {
        guard let data = try? JSONEncoder().encode(self) else { return }
        UserDefaults.standard.set(data, forKey: Self.defaultsKey)
    }

    /// `rect` clamped to a display of `size` points, or nil if too little is left
    /// (the display shrank or changed since the area was chosen).
    func clamped(to size: CGSize) -> CGRect? {
        let r = rect.intersection(CGRect(origin: .zero, size: size)).integral
        guard !r.isNull, r.width >= Self.minimumSide, r.height >= Self.minimumSide else { return nil }
        return r
    }
}

/// Visibility options for display captures and the mouse cursor.
struct ScreenCaptureOptions: Codable, Equatable, Hashable, Sendable {
    /// Excludes Gild's own windows from display captures.
    var hideApp: Bool = true
    /// Includes the macOS menu bar in display captures.
    var showMenuBar: Bool = true
    /// Includes the Dock and ⌘Tab App Switcher (`com.apple.dock`) in display captures.
    var showDockAndSwitcher: Bool = true
    /// Includes macOS notifications (`com.apple.notificationcenterui`) in display captures.
    var showNotifications: Bool = true
    /// Includes Control Center and Spotlight (`com.apple.controlcenter`, `com.apple.Spotlight`) in display captures.
    var showControlCenterAndSpotlight: Bool = true
    /// Shows the mouse cursor in screen captures.
    var showCursor: Bool = true

    private static let defaultsKey = "ciak.screenCaptureOptions"

    /// Bundle identifiers to exclude from display captures based on the active toggles.
    var excludedBundleIdentifiers: Set<String> {
        var ids = Set<String>()
        if hideApp, let bundleID = Bundle.main.bundleIdentifier {
            ids.insert(bundleID)
        }
        if !showDockAndSwitcher {
            ids.insert("com.apple.dock")
        }
        if !showNotifications {
            ids.insert("com.apple.notificationcenterui")
        }
        if !showControlCenterAndSpotlight {
            ids.insert("com.apple.controlcenter")
            ids.insert("com.apple.Spotlight")
        }
        return ids
    }

    /// True when any display system element (menu bar, Dock, notifications, etc.) is hidden.
    var hasCustomVisibility: Bool {
        !showMenuBar || !showDockAndSwitcher || !showNotifications || !showControlCenterAndSpotlight || !showCursor || !hideApp
    }

    /// Concise key representing the option values for stream reconfiguration checks.
    var sourceKey: String {
        [hideApp, showMenuBar, showDockAndSwitcher, showNotifications, showControlCenterAndSpotlight, showCursor]
            .map { $0 ? "1" : "0" }
            .joined()
    }

    static func load() -> ScreenCaptureOptions {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let options = try? JSONDecoder().decode(ScreenCaptureOptions.self, from: data)
        else {
            return ScreenCaptureOptions()
        }
        return options
    }

    func save() {
        guard let data = try? JSONEncoder().encode(self) else { return }
        UserDefaults.standard.set(data, forKey: Self.defaultsKey)
    }
}

/// Lists what can be captured.
enum CaptureSources {
    /// Built-in, Continuity (iPhone) and external (USB) cameras, built-in first.
    static func cameras() -> [AVCaptureDevice] {
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .continuityCamera, .external],
            mediaType: .video, position: .unspecified)
        return session.devices.sorted { rank($0) < rank($1) }
    }

    private static func rank(_ device: AVCaptureDevice) -> Int {
        if device.deviceType == .builtInWideAngleCamera { return 0 }
        return 1
    }

    static func defaultMicrophone() -> AVCaptureDevice? {
        AVCaptureDevice.default(for: .audio)
    }

    /// Available audio inputs: system default first, then built-in, then others.
    static func microphones() -> [AVCaptureDevice] {
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio, position: .unspecified)
        let defaultID = AVCaptureDevice.default(for: .audio)?.uniqueID
        return session.devices.sorted { a, b in
            let ra = micRank(a, defaultID: defaultID)
            let rb = micRank(b, defaultID: defaultID)
            if ra != rb { return ra < rb }
            return a.localizedName.localizedCaseInsensitiveCompare(b.localizedName) == .orderedAscending
        }
    }

    private static func micRank(_ device: AVCaptureDevice, defaultID: String?) -> Int {
        if let defaultID, device.uniqueID == defaultID { return 0 }
        if device.deviceType == .microphone { return 1 }
        return 2
    }

    static func shareableContent() async throws -> SCShareableContent {
        // Include off-screen and desktop-layer system apps (Dock/⌘Tab, Control Center,
        // Notifications, Spotlight) so `SCContentFilter(display:excludingApplications:)`
        // reliably excludes their transient overlays when toggled off.
        try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
    }

    /// Displays first, then the selected area (if its display is still
    /// connected), then normal on-screen app windows (not Gild's own).
    static func screenChoices(in content: SCShareableContent, area: CaptureArea? = nil) -> [ScreenChoice] {
        var displays = content.displays.enumerated().map { index, display in
            ScreenChoice(id: "display-\(display.displayID)", title: "Display \(index + 1) (\(display.width)x\(display.height))")
        }
        if let area, let display = content.displays.first(where: { $0.displayID == area.displayID }),
           area.clamped(to: display.frame.size) != nil {
            displays.append(ScreenChoice(id: CaptureArea.choiceID, title: area.title))
        }
        let windows = content.windows
            .filter { window in
                window.isOnScreen && window.windowLayer == 0
                    && window.frame.width >= 200 && window.frame.height >= 150
                    && window.owningApplication?.bundleIdentifier != Bundle.main.bundleIdentifier
                    && !(window.owningApplication?.applicationName ?? "").isEmpty
            }
            .map { window in
                let app = window.owningApplication?.applicationName ?? "?"
                let title = window.title.flatMap { $0.isEmpty ? nil : $0 }
                return ScreenChoice(id: "window-\(window.windowID)", title: title.map { "\(app): \($0)" } ?? app)
            }
        return displays + windows
    }

    /// The content filter for a choice. Display recordings respect `options`
    /// for app/system UI visibility and menu bar inclusion.
    static func filter(for id: String, in content: SCShareableContent,
                       options: ScreenCaptureOptions = ScreenCaptureOptions(),
                       area: CaptureArea? = nil) -> SCContentFilter? {
        let areaDisplay = id == CaptureArea.choiceID
            ? area.flatMap { area in content.displays.first { $0.displayID == area.displayID } }
            : nil
        if let display = areaDisplay ?? content.displays.first(where: { "display-\($0.displayID)" == id }) {
            let excludedIDs = options.excludedBundleIdentifiers
            let excludedApps = content.applications.filter { app in
                let bid = app.bundleIdentifier
                if excludedIDs.contains(bid) { return true }
                if !options.showDockAndSwitcher && bid.hasPrefix("com.apple.dock.") { return true }
                if !options.showMenuBar && bid == "com.apple.SystemUIServer" { return true }
                return false
            }
            let filter = SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: [])
            filter.includeMenuBar = options.showMenuBar
            return filter
        }
        if let window = content.windows.first(where: { "window-\($0.windowID)" == id }) {
            return SCContentFilter(desktopIndependentWindow: window)
        }
        return nil
    }

    /// Top inset in points to crop out of a display recording when the menu bar
    /// is turned off, removing both the menu bar and any MacBook notch strip.
    @MainActor
    static func menuBarCrop(for id: String, in content: SCShareableContent,
                            options: ScreenCaptureOptions) -> CGFloat {
        guard !options.showMenuBar,
              let display = content.displays.first(where: { "display-\($0.displayID)" == id })
        else { return 0 }
        guard let screen = NSScreen.screens.first(where: { screen in
            (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display.displayID
        }) else {
            return ceil(NSStatusBar.system.thickness)
        }
        let visibleTopGap = max(0, screen.frame.maxY - screen.visibleFrame.maxY)
        let notchTop = screen.safeAreaInsets.top
        return ceil(max(visibleTopGap, notchTop))
    }

    /// Global Quartz rect (top-left origin, points) of the captured display
    /// (minus `topCrop`) or window, used to normalize cursor coordinates.
    @MainActor
    static func captureBounds(for id: String, in content: SCShareableContent, topCrop: CGFloat,
                              areaRect: CGRect? = nil, areaDisplayID: CGDirectDisplayID? = nil) -> CGRect? {
        if id == CaptureArea.choiceID {
            guard let areaRect, let display = content.displays.first(where: { $0.displayID == areaDisplayID }) else { return nil }
            return areaRect.offsetBy(dx: display.frame.minX, dy: display.frame.minY)
        }
        if let display = content.displays.first(where: { "display-\($0.displayID)" == id }) {
            var f = display.frame
            if topCrop > 0 && topCrop < f.height - 100 {
                f.origin.y += topCrop
                f.size.height -= topCrop
            }
            return f
        }
        if let window = content.windows.first(where: { "window-\($0.windowID)" == id }) {
            return window.frame
        }
        return nil
    }
}
