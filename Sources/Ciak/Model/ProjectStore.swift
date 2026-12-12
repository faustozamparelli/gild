import AVFoundation
import Foundation

/// Projects live in `~/Library/Application Support/Ciak/Projects/<uuid>/`
/// with `project.json` and the clip movies in `clips/`.
struct ProjectStore {
    let root: URL

    init(root: URL = ProjectStore.defaultRoot) {
        self.root = root
    }

    /// `--projects-root=<folder>` in the launch arguments puts projects (and
    /// the self-test log, next to them) elsewhere, so tests never touch, or
    /// crash-recover, the real projects.
    static var defaultRoot: URL {
        if let custom = CommandLine.arguments.first(where: { $0.hasPrefix("--projects-root=") }) {
            return URL(fileURLWithPath: String(custom.dropFirst("--projects-root=".count)), isDirectory: true)
                .appendingPathComponent("Projects", isDirectory: true)
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Ciak/Projects", isDirectory: true)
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

    /// Projects are deleted after export, so any project still on disk is unfinished.
    func mostRecent() -> Project? { all().first }

    /// Removes the project's folder with all its clips (used after export).
    func delete(_ project: Project) throws {
        try FileManager.default.removeItem(at: folder(for: project.id))
    }

    /// After a crash, clips left in `.recording` are kept if their file is
    /// readable (clip files are written with movie fragments, so they play up
    /// to the last fragment) and dropped otherwise.
    func recover(_ project: Project) async -> Project {
        var project = project
        var changed = false
        for clip in project.clips where clip.status == .recording {
            let url = clipURL(clip, in: project)
            let duration = (try? await AVURLAsset(url: url).load(.duration).seconds) ?? 0
            if duration.isFinite, duration > 0.2 {
                if let index = project.clips.firstIndex(where: { $0.id == clip.id }) {
                    project.clips[index].status = .complete
                    project.clips[index].duration = duration
                }
            } else {
                try? FileManager.default.removeItem(at: url)
                project.clips.removeAll { $0.id == clip.id }
            }
            changed = true
        }
        if changed { try? save(project) }
        return project
    }
}
