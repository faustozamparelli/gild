import AVFoundation
import Foundation

/// Projects live in `~/Library/Application Support/Gild/Projects/<uuid>/`
/// (or a user-chosen folder) with `project.json` and the clip movies in `clips/`.
struct ProjectStore {
    let root: URL

    init(root: URL = ProjectStore.defaultRoot) {
        self.root = root
    }

    private static let customRootDefaultsKey = "ciak.projectsRoot"

    /// Default application support folder (`~/Library/Application Support/Gild`).
    /// Migrates legacy `~/Library/Application Support/Ciak` on first access.
    static let appSupportFolder: URL = {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let gild = base.appendingPathComponent("Gild", isDirectory: true)
        let legacy = legacyAppSupportFolder
        if !fm.fileExists(atPath: gild.path), fm.fileExists(atPath: legacy.path) {
            do {
                try fm.moveItem(at: legacy, to: gild)
            } catch {
                do {
                    try fm.copyItem(at: legacy, to: gild)
                } catch {
                    // Move and copy both failed: drop the partial copy and keep using the intact legacy folder (retried next launch).
                    try? fm.removeItem(at: gild)
                    return legacy
                }
            }
        }
        return gild
    }()

    /// Pre-rename application support folder (`~/Library/Application Support/Ciak`).
    static var legacyAppSupportFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Ciak", isDirectory: true)
    }

    /// Maps a path inside the legacy Ciak folder to the same path in the Gild
    /// folder, when the old file is gone and the new one exists (after the
    /// one-time move); otherwise returns `path` unchanged.
    static func migratedPath(_ path: String) -> String {
        let legacyPrefix = legacyAppSupportFolder.path + "/"
        guard path.hasPrefix(legacyPrefix) else { return path }
        let fm = FileManager.default
        let rewritten = appSupportFolder.path + "/" + path.dropFirst(legacyPrefix.count)
        guard !fm.fileExists(atPath: path), fm.fileExists(atPath: rewritten) else { return path }
        return rewritten
    }

    /// Standard projects folder (`~/Library/Application Support/Gild/Projects`).
    static var standardRoot: URL {
        appSupportFolder.appendingPathComponent("Projects", isDirectory: true)
    }

    /// User-chosen projects folder persisted in `UserDefaults`, or `nil` for default.
    static var customRoot: URL? {
        get {
            guard let path = UserDefaults.standard.string(forKey: customRootDefaultsKey), !path.isEmpty else {
                return nil
            }
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        set {
            if let url = newValue, url.standardizedFileURL != standardRoot.standardizedFileURL {
                UserDefaults.standard.set(url.standardizedFileURL.path, forKey: customRootDefaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: customRootDefaultsKey)
            }
        }
    }

    /// `--projects-root=<folder>` in the launch arguments puts projects (and
    /// the self-test log, next to them) elsewhere, so tests never touch, or
    /// crash-recover, the real projects. Otherwise uses the user-chosen folder
    /// if set (falling back to `standardRoot` if on an unmounted external volume),
    /// or `standardRoot`.
    static var defaultRoot: URL {
        if let custom = CommandLine.arguments.first(where: { $0.hasPrefix("--projects-root=") }) {
            return URL(fileURLWithPath: String(custom.dropFirst("--projects-root=".count)), isDirectory: true)
                .appendingPathComponent("Projects", isDirectory: true)
        }
        if let custom = customRoot {
            let standardized = custom.standardizedFileURL
            if standardized.path.hasPrefix("/Volumes/") {
                let components = standardized.pathComponents
                if components.count >= 3 {
                    let volumeRoot = "/Volumes/" + components[2]
                    var isDir: ObjCBool = false
                    if !FileManager.default.fileExists(atPath: volumeRoot, isDirectory: &isDir) || !isDir.boolValue {
                        return standardRoot
                    }
                } else {
                    return standardRoot
                }
            }
            return custom
        }
        return standardRoot
    }

    /// Human-friendly path with `~` replacing the user's home directory.
    var displayPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        let full = root.standardizedFileURL.path
        if full == home { return "~" }
        if full.hasPrefix(home + "/") {
            return "~" + full.dropFirst(home.count)
        }
        return full
    }

    func folder(for id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
    func clipsFolder(for id: UUID) -> URL { folder(for: id).appendingPathComponent("clips", isDirectory: true) }
    func clipURL(_ clip: Clip, in project: Project) -> URL { clipsFolder(for: project.id).appendingPathComponent(clip.fileName) }

    func create(name: String) throws -> Project {
        let project = Project(name: name)
        try FileManager.default.createDirectory(at: clipsFolder(for: project.id), withIntermediateDirectories: true)
        try save(project)
        return project
    }

    /// Writes `project.json` atomically (temporary file, then rename).
    func save(_ project: Project) throws {
        var project = project
        project.modifiedAt = Date()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(project).write(to: folder(for: project.id).appendingPathComponent("project.json"), options: .atomic)
    }

    func load(id: UUID) throws -> Project {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Project.self, from: Data(contentsOf: folder(for: id).appendingPathComponent("project.json")))
    }

    /// Every readable project, most recently modified first.
    func all() -> [Project] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return folders.compactMap { UUID(uuidString: $0.lastPathComponent).flatMap { try? load(id: $0) } }
            .sorted { $0.modifiedAt > $1.modifiedAt }
    }

    /// Most recently modified project on disk, if any.
    func mostRecent() -> Project? { all().first }

    /// Removes the project's folder with all its clips.
    func delete(_ project: Project) throws {
        try FileManager.default.removeItem(at: folder(for: project.id))
    }

    /// After a crash, clips left in `.recording` are kept if their file is
    /// readable (clip files are written with movie fragments, so they play up
    /// to the last fragment) and dropped otherwise.
    func recover(_ project: Project) async -> Project {
        var project = project
        var changed = false
        let projectFolder = folder(for: project.id)
        for clip in project.clips where clip.status == .recording {
            let url = clipURL(clip, in: project)
            let asset = AVURLAsset(url: url)
            let hasExpectedVideo = clip.hasScreen || clip.hasCamera
            // Keep/drop is decided on the longest track (a static screen can
            // leave its track ~1 frame long next to a full camera track); the
            // clip's duration is the shortest track when that is usable.
            let duration: Double
            let longest: Double
            if hasExpectedVideo {
                let videoTracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
                var minVideoDuration: Double?
                var maxVideoDuration: Double = 0
                for track in videoTracks {
                    if let range = try? await track.load(.timeRange) {
                        let seconds = range.duration.seconds
                        if seconds.isFinite, seconds > 0 {
                            minVideoDuration = min(minVideoDuration ?? seconds, seconds)
                            maxVideoDuration = max(maxVideoDuration, seconds)
                        }
                    }
                }
                let assetDuration = (try? await asset.load(.duration).seconds) ?? 0
                longest = max(maxVideoDuration, assetDuration.isFinite ? assetDuration : 0)
                if let minVideoDuration, minVideoDuration > 0.2 {
                    duration = minVideoDuration
                } else {
                    duration = maxVideoDuration > 0 ? maxVideoDuration : longest
                }
            } else {
                duration = (try? await asset.load(.duration).seconds) ?? 0
                longest = duration
            }
            if longest.isFinite, longest > 0.2, duration.isFinite, duration > 0 {
                if let index = project.clips.firstIndex(where: { $0.id == clip.id }) {
                    project.clips[index].status = .complete
                    project.clips[index].duration = duration
                }
            } else {
                project.clips.removeAll { $0.id == clip.id }
                if !project.uses(clip.fileName) {
                    try? FileManager.default.removeItem(at: url)
                    try? FileManager.default.removeItem(at: CursorFiles.url(clipFileName: clip.fileName, projectFolder: projectFolder))
                    try? FileManager.default.removeItem(at: TranscriptFiles.url(clipFileName: clip.fileName, projectFolder: projectFolder))
                }
            }
            changed = true
        }
        if project.status == .recording && !project.clips.contains(where: { $0.status == .recording }) {
            project.status = .recorded
            changed = true
        }
        if changed { try? save(project) }
        return project
    }
}
