import Foundation

/// Which sources a clip records. The editor may show a clip with another
/// layout later, but it can only use the sources recorded here.
enum RecordingMode: String, Codable, CaseIterable, Identifiable {
    case face, faceAndScreen, screen

    var id: String { rawValue }

    var title: String {
        switch self {
        case .face: "Face"
        case .faceAndScreen: "Face + Screen"
        case .screen: "Screen"
        }
    }

    var capturesScreen: Bool { self != .face }
    var capturesCamera: Bool { self != .screen }

    /// Tracks written for this mode, in file order.
    var tracks: [TrackRole] {
        switch self {
        case .face: [.camera, .systemAudio, .microphone]
        case .faceAndScreen: [.screen, .camera, .systemAudio, .microphone]
        case .screen: [.screen, .systemAudio, .microphone]
        }
    }
}

/// What a track in a clip file carries. Tracks are written in the order of
/// `Clip.tracks` (track IDs 1, 2, ... in that order), and each track also
/// carries its role as its QuickTime track name (user data "name").
enum TrackRole: String, Codable, CaseIterable {
    case screen, camera, systemAudio, microphone

    var isAudio: Bool { self == .systemAudio || self == .microphone }
}

/// How the editor shows a clip. `nil` on a clip means "the default for its mode".
enum ClipLayout: String, Codable, CaseIterable {
    case face            // camera full frame
    case screen          // screen full frame
    case screenWithFace  // screen with the camera in a corner
    case sideBySide      // screen and camera next to each other
}

/// A stretch of a clip played at another speed. Times are seconds in the
/// clip's own timeline (0 = first frame of the file).
struct SpeedRegion: Codable, Hashable {
    var start: Double
    var end: Double
    var rate: Double
}

struct Clip: Codable, Identifiable, Hashable {
    enum Status: String, Codable {
        case recording  // file is being written (or the app crashed while writing it)
        case complete
    }

    var id = UUID()
    /// File name inside the project's `clips/` folder, e.g. "clip-0001.mov".
    var fileName: String
    var mode: RecordingMode
    /// Track roles in file order.
    var tracks: [TrackRole]
    var status: Status = .recording
    /// Seconds; 0 until the clip is complete.
    var duration: Double = 0
    var createdAt = Date()

    // Editor fields, all neutral by default.
    var trimIn: Double = 0
    /// `nil` means the end of the clip.
    var trimOut: Double?
    var speedRegions: [SpeedRegion] = []
    var layoutOverride: ClipLayout?
    /// Soft delete from the editor; the file stays until the project is deleted.
    var isDeleted = false
}

struct Project: Codable, Identifiable {
    enum Status: String, Codable {
        case recording  // a recording session is open or was interrupted
        case recorded   // recording stopped; ready for editing
    }

    static let currentFormatVersion = 1

    var formatVersion = Project.currentFormatVersion
    var id = UUID()
    var name: String
    var createdAt = Date()
    var modifiedAt = Date()
    var status: Status = .recording
    /// Next clip number; numbers are never reused, so a discarded clip's name
    /// never comes back.
    var nextClipNumber = 1
    var clips: [Clip] = []

    var completeClips: [Clip] { clips.filter { $0.status == .complete && !$0.isDeleted } }
    var recordedDuration: Double { completeClips.reduce(0) { $0 + $1.duration } }
}
