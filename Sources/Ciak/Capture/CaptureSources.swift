import AVFoundation
import ScreenCaptureKit

/// A display or window the user can record.
struct ScreenChoice: Identifiable, Hashable {
    let id: String
    let title: String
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
        if device.localizedName == "MacBook Air Camera" { return 0 }
        if device.deviceType == .builtInWideAngleCamera { return 1 }
        return 2
    }

    static func defaultMicrophone() -> AVCaptureDevice? {
        AVCaptureDevice.default(for: .audio)
    }

    static func shareableContent() async throws -> SCShareableContent {
        try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
    }

    /// Displays first, then normal app windows (not Ciak's own).
    static func screenChoices(in content: SCShareableContent) -> [ScreenChoice] {
        let displays = content.displays.enumerated().map { index, display in
            ScreenChoice(id: "display-\(display.displayID)", title: "Display \(index + 1) (\(display.width)x\(display.height))")
        }
        let windows = content.windows
            .filter { window in
                window.windowLayer == 0 && window.frame.width >= 200 && window.frame.height >= 150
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

    /// The content filter for a choice. Ciak's own windows are left out of
    /// display recordings.
    static func filter(for id: String, in content: SCShareableContent) -> SCContentFilter? {
        if let display = content.displays.first(where: { "display-\($0.displayID)" == id }) {
            let ciak = content.applications.filter { $0.bundleIdentifier == Bundle.main.bundleIdentifier }
            return SCContentFilter(display: display, excludingApplications: ciak, exceptingWindows: [])
        }
        if let window = content.windows.first(where: { "window-\($0.windowID)" == id }) {
            return SCContentFilter(desktopIndependentWindow: window)
        }
        return nil
    }
}
