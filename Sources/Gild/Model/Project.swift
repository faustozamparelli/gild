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

/// How the editor shows a clip. `nil` on a clip means "the project's default".
enum ClipLayout: String, Codable, CaseIterable, Identifiable {
    case face               // camera full frame
    case faceFramed         // camera inset on the backdrop
    case screen             // screen full frame
    case screenWithFace     // screen with circular camera in a corner
    case screenWithCard     // screen with 16:9 camera card in a corner
    case sideBySide         // screen and camera next to each other (VideoStyle.swapSides puts the camera first)
    case splitFiftyFifty    // equal 50/50 split side by side
    case faceWithScreen     // full-frame camera with floating screen PiP

    /// Raw value of the former camera-first side-by-side layout, now
    /// `.sideBySide` with `VideoStyle.swapSides`.
    static let legacySideBySideReversed = "sideBySideReversed"

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        guard let layout = ClipLayout(rawValue: raw == Self.legacySideBySideReversed ? "sideBySide" : raw) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Unknown layout \(raw)"))
        }
        self = layout
    }

    var id: String { rawValue }

    var title: String {
        switch self {
        case .face: "Face"
        case .faceFramed: "Face framed"
        case .screen: "Screen"
        case .screenWithFace: "Screen + face"
        case .screenWithCard: "Screen + card"
        case .sideBySide: "Side by side"
        case .splitFiftyFifty: "Split 50/50"
        case .faceWithScreen: "Face + screen PiP"
        }
    }

    /// Layouts whose two halves `VideoStyle.swapSides` can swap.
    var supportsSwap: Bool { self == .sideBySide || self == .splitFiftyFifty }

    var usesScreen: Bool { self != .face && self != .faceFramed }
    var usesCamera: Bool { self != .screen }
    var cameraOnTop: Bool { self != .faceWithScreen }
    var hasFloatingOverlay: Bool {
        self == .screenWithFace || self == .screenWithCard || self == .faceWithScreen
    }

    /// The layout actually shown for a clip with these sources: a layout that
    /// needs a source the clip did not record falls back to what it has.
    func resolved(hasScreen: Bool, hasCamera: Bool) -> ClipLayout {
        if !hasScreen && !hasCamera { return .face }
        if !hasScreen { return usesScreen ? .face : self }
        if !hasCamera { return usesCamera ? .screen : self }
        return self
    }
}

/// A stretch of a clip, in seconds of the clip's own timeline (0 = first frame of the file).
struct ClipRange: Codable, Hashable {
    var start: Double
    var end: Double

    var duration: Double { end - start }
}

/// A stretch of a clip played at another speed. Times are seconds in the
/// clip's own timeline (0 = first frame of the file).
struct SpeedRegion: Codable, Hashable {
    var start: Double
    var end: Double
    var rate: Double
}

/// One entry of the edited video. Several entries can share one recorded file
/// (a split makes two entries with the same `fileName` and different trims),
/// so a file is deleted only when no entry uses it.
///
/// The part of the file an entry plays is `trimIn..<trimOut` minus `cuts`,
/// played at `speed`. All times are seconds in the file's own timeline.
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
    /// Not used by the editor yet (whole-clip `speed` instead); kept for the file format.
    var speedRegions: [SpeedRegion] = []
    var layoutOverride: ClipLayout?
    /// `nil` uses the project default; `true` forces on, `false` forces off.
    var autoZoomOverride: Bool?
    /// Soft delete from the editor; the file stays until the project is deleted.
    var isDeleted = false
    /// Removed stretches (from the transcript or the editor), unsorted, may overlap.
    var cuts: [ClipRange] = []
    /// Playback rate of the whole clip (1 = normal; audio keeps its pitch).
    var speed: Double = 1
    /// Silences this clip's microphone track in the edited video.
    var microphoneMuted = false
    /// Silences this clip's Mac (system) audio track in the edited video.
    var systemAudioMuted = false
    /// Text drawn over this clip. Timed in file time, so a split keeps each
    /// text in the half where it plays, and cuts hide it with the cut part.
    var texts: [ClipText] = []

    var hasScreen: Bool { tracks.contains(.screen) }
    var hasCamera: Bool { tracks.contains(.camera) }

    /// End of the played part of the file.
    var playEnd: Double { min(trimOut ?? duration, duration) }

    /// Shortest piece worth keeping (about one frame): shorter leftovers of
    /// cuts are dropped.
    static let minimumPiece = 1.0 / 30

    /// The parts of the file that play, in order: `trimIn..<playEnd` minus the cuts.
    var keptRanges: [ClipRange] {
        var pieces: [ClipRange] = []
        var cursor = trimIn
        for cut in cuts.sorted(by: { $0.start < $1.start }) where cut.end > cut.start && cut.end > cursor {
            if cut.start >= playEnd { break }
            if cut.start > cursor { pieces.append(ClipRange(start: cursor, end: cut.start)) }
            cursor = max(cursor, cut.end)
        }
        if playEnd > cursor { pieces.append(ClipRange(start: cursor, end: playEnd)) }
        return pieces.filter { $0.duration >= Self.minimumPiece }
    }

    /// Seconds this entry lasts in the edited video.
    var editedDuration: Double { keptRanges.reduce(0) { $0 + $1.duration } / speed }

    /// The file time shown `offset` seconds into this entry (edited time).
    func sourceTime(atEditedOffset offset: Double) -> Double {
        var remaining = max(0, offset) * speed
        let ranges = keptRanges
        for range in ranges {
            if remaining <= range.duration { return range.start + remaining }
            remaining -= range.duration
        }
        return ranges.last?.end ?? trimIn
    }

    /// Whether file time `time` plays in this entry (inside a kept range).
    func plays(_ time: Double) -> Bool { keptRanges.contains { time >= $0.start && time < $0.end } }

    /// Edited offset of file time `time` (the start of the next kept part if `time` was cut).
    func editedOffset(ofSourceTime time: Double) -> Double {
        var offset = 0.0
        for range in keptRanges {
            if time < range.end { return (offset + max(0, time - range.start)) / speed }
            offset += range.duration
        }
        return offset / speed
    }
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
    /// Look of the edited video (background, padding, camera bubble, audio levels).
    var style = VideoStyle()
    /// When the project was last exported.
    var exportedAt: Date?

    var completeClips: [Clip] { clips.filter { $0.status == .complete && !$0.isDeleted } }
    var recordedDuration: Double {
        var seen: Set<String> = []
        var total = 0.0
        for clip in completeClips where seen.insert(clip.fileName).inserted {
            total += clip.duration
        }
        return total
    }
    /// Clips that make up the edited video, in order.
    var editedClips: [Clip] { completeClips.filter { $0.editedDuration > 0 } }
    var editedDuration: Double { editedClips.reduce(0) { $0 + $1.editedDuration } }

    /// Whether any entry still uses `fileName`.
    func uses(_ fileName: String) -> Bool { clips.contains { $0.fileName == fileName } }
}

// Decoding with defaults, so project.json files written before a field
// existed still load (the synthesized decoder would require every key).
extension Clip {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        fileName = try c.decode(String.self, forKey: .fileName)
        let decodedTracks = try c.decode([TrackRole].self, forKey: .tracks)
        tracks = decodedTracks
        if let decodedMode = try? c.decode(RecordingMode.self, forKey: .mode) {
            mode = decodedMode
        } else if decodedTracks.contains(.screen) && decodedTracks.contains(.camera) {
            mode = .faceAndScreen
        } else if decodedTracks.contains(.screen) {
            mode = .screen
        } else {
            mode = .face
        }
        status = (try? c.decodeIfPresent(Status.self, forKey: .status)) ?? .complete
        let rawDuration = (try? c.decodeIfPresent(Double.self, forKey: .duration)) ?? 0
        duration = rawDuration.isFinite ? max(0, rawDuration) : 0
        createdAt = (try? c.decodeIfPresent(Date.self, forKey: .createdAt)) ?? Date()
        let rawTrimIn = (try? c.decodeIfPresent(Double.self, forKey: .trimIn)) ?? 0
        trimIn = rawTrimIn.isFinite ? max(0, rawTrimIn) : 0
        if let rawTrimOut = try? c.decodeIfPresent(Double.self, forKey: .trimOut), rawTrimOut.isFinite {
            trimOut = max(0, rawTrimOut)
        } else {
            trimOut = nil
        }
        speedRegions = (try? c.decodeIfPresent([SpeedRegion].self, forKey: .speedRegions)) ?? []
        layoutOverride = (try? c.decodeIfPresent(ClipLayout.self, forKey: .layoutOverride)) ?? nil
        autoZoomOverride = (try? c.decodeIfPresent(Bool.self, forKey: .autoZoomOverride)) ?? nil
        isDeleted = (try? c.decodeIfPresent(Bool.self, forKey: .isDeleted)) ?? false
        cuts = (try? c.decodeIfPresent([ClipRange].self, forKey: .cuts)) ?? []
        let rawSpeed = (try? c.decodeIfPresent(Double.self, forKey: .speed)) ?? 1
        speed = rawSpeed.isFinite ? min(max(rawSpeed, 0.25), 4.0) : 1
        microphoneMuted = (try? c.decodeIfPresent(Bool.self, forKey: .microphoneMuted)) ?? false
        systemAudioMuted = (try? c.decodeIfPresent(Bool.self, forKey: .systemAudioMuted)) ?? false
        texts = (try? c.decodeIfPresent([ClipText].self, forKey: .texts)) ?? []
    }
}

/// Words drawn over the video for a stretch of one clip.
struct ClipText: Codable, Hashable, Identifiable {
    enum Look: String, Codable, CaseIterable, Identifiable {
        /// White letters with a soft shadow.
        case shadow
        /// White letters on a dark rounded box.
        case box
        /// Dark letters on a white rounded box.
        case light

        var id: String { rawValue }
        var title: String {
            switch self {
            case .shadow: "Shadow"
            case .box: "Dark box"
            case .light: "Light box"
            }
        }
    }

    var id = UUID()
    var text: String
    /// File time (seconds into the clip's recording) where it appears and disappears.
    var start: Double
    var end: Double
    /// Center of the text as fractions of the frame (0, 0 is the top left).
    var x = 0.5
    var y = 0.5
    /// Letter size in pixels on a 1080-pixel-high frame.
    var size = 72.0
    var look = Look.shadow

    static let sizeRange = 24.0...200.0

    init(text: String, start: Double, end: Double) {
        self.text = text
        self.start = start
        self.end = end
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        text = (try? c.decodeIfPresent(String.self, forKey: .text)) ?? ""
        start = (try? c.decodeIfPresent(Double.self, forKey: .start)) ?? 0
        end = max(start, (try? c.decodeIfPresent(Double.self, forKey: .end)) ?? start)
        x = min(1, max(0, (try? c.decodeIfPresent(Double.self, forKey: .x)) ?? 0.5))
        y = min(1, max(0, (try? c.decodeIfPresent(Double.self, forKey: .y)) ?? 0.5))
        size = min(Self.sizeRange.upperBound, max(Self.sizeRange.lowerBound, (try? c.decodeIfPresent(Double.self, forKey: .size)) ?? 72))
        look = (try? c.decodeIfPresent(Look.self, forKey: .look)) ?? .shadow
    }
}

extension Clip {
    /// Where each text shows in this entry, in edited seconds from its start
    /// (one piece per kept part it overlaps; none if it was trimmed or cut away).
    /// A piece fades in or out only where the text itself begins or ends, so
    /// a cut or split inside a text doesn't make it blink.
    func textPieces() -> [(text: ClipText, start: Double, end: Double, fadesIn: Bool, fadesOut: Bool)] {
        guard !texts.isEmpty else { return [] }
        var pieces: [(ClipText, Double, Double, Bool, Bool)] = []
        var offset = 0.0
        for range in keptRanges {
            for text in texts {
                let from = max(text.start, range.start), to = min(text.end, range.end)
                if to - from > 0.01 {
                    pieces.append((text, (offset + from - range.start) / speed, (offset + to - range.start) / speed,
                                   from <= text.start + 0.001, to >= text.end - 0.001))
                }
            }
            offset += range.duration
        }
        return pieces
    }
}

extension Project {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        formatVersion = try c.decodeIfPresent(Int.self, forKey: .formatVersion) ?? 1
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "Recording"
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        modifiedAt = try c.decodeIfPresent(Date.self, forKey: .modifiedAt) ?? Date()
        status = try c.decodeIfPresent(Status.self, forKey: .status) ?? .recorded
        nextClipNumber = try c.decodeIfPresent(Int.self, forKey: .nextClipNumber) ?? 1
        clips = try c.decodeIfPresent([Clip].self, forKey: .clips) ?? []
        style = try c.decodeIfPresent(VideoStyle.self, forKey: .style) ?? VideoStyle()
        exportedAt = try? c.decodeIfPresent(Date.self, forKey: .exportedAt)
    }
}
