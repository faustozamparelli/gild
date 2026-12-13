import AVFoundation
import Observation

/// Small pictures along each recorded file for the timeline: up to 12 per
/// video track (screen and camera), made once per file at low priority after
/// the clip is finished, and kept in memory. The timeline picks the track its
/// clip's layout mainly shows.
@MainActor
@Observable
final class Thumbnails {
    struct Frame {
        var time: Double
        var image: CGImage
    }

    private struct Job {
        let token = UUID()
        let name: String
        let url: URL
        let trackID: CMPersistentTrackID
        let duration: Double
    }

    private static let maxConcurrent = 2

    /// By `key(path:role:)` (file names repeat across projects).
    private(set) var frames: [String: [Frame]] = [:]
    @ObservationIgnored private var requested: Set<String> = []
    @ObservationIgnored private var queue: [Job] = []
    @ObservationIgnored private var activeTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var activeTokens: [String: UUID] = [:]
    @ObservationIgnored private var generation: UInt64 = 0

    private static func key(path: String, role: TrackRole) -> String { "\(path)#\(role.rawValue)" }
    private static func path(ofKey key: String) -> String {
        key.lastIndex(of: "#").map { String(key[..<$0]) } ?? key
    }

    /// Starts making pictures of each video track of `clip` that has none yet.
    func request(_ clip: Clip, url: URL) {
        guard clip.status == .complete else { return }
        for role in [TrackRole.screen, .camera] {
            guard let index = clip.tracks.firstIndex(of: role) else { continue }
            let name = Self.key(path: url.path, role: role)
            guard frames[name] == nil, !requested.contains(name) else { continue }
            requested.insert(name)
            queue.append(Job(name: name, url: url, trackID: CMPersistentTrackID(index + 1), duration: clip.duration))
        }
        drainQueue()
    }

    /// Prunes a discarded clip from cached frames, pending queue, and active tasks.
    func remove(fileName: String) {
        let matches: (String) -> Bool = { key in
            let path = Self.path(ofKey: key)
            return path == fileName || URL(fileURLWithPath: path).lastPathComponent == fileName
        }
        for key in Array(frames.keys) where matches(key) {
            frames.removeValue(forKey: key)
        }
        requested = requested.filter { !matches($0) }
        queue.removeAll { matches($0.name) }
        for (key, task) in activeTasks where matches(key) {
            task.cancel()
            activeTasks.removeValue(forKey: key)
            activeTokens.removeValue(forKey: key)
        }
        drainQueue()
    }

    func removeAll() {
        generation &+= 1
        for task in activeTasks.values { task.cancel() }
        activeTasks.removeAll()
        activeTokens.removeAll()
        queue.removeAll()
        requested.removeAll()
        frames = [:]
    }

    /// The picture of `role`'s track in the file at `url` closest to file time `time`.
    func image(for url: URL, role: TrackRole, at time: Double) -> CGImage? {
        frames[Self.key(path: url.path, role: role)]?.min { abs($0.time - time) < abs($1.time - time) }?.image
    }

    private func drainQueue() {
        while activeTasks.count < Self.maxConcurrent, !queue.isEmpty {
            let job = queue.removeFirst()
            guard requested.contains(job.name), frames[job.name] == nil, activeTasks[job.name] == nil else { continue }
            let gen = generation
            let token = job.token
            let task = Task.detached(priority: .utility) {
                let made = await Self.make(url: job.url, trackID: job.trackID, duration: job.duration)
                await MainActor.run {
                    guard self.generation == gen, self.activeTokens[job.name] == token else { return }
                    self.activeTokens.removeValue(forKey: job.name)
                    self.activeTasks.removeValue(forKey: job.name)
                    let stillWanted = self.requested.remove(job.name) != nil
                    if stillWanted, !made.isEmpty {
                        self.frames[job.name] = made
                    }
                    self.drainQueue()
                }
            }
            activeTokens[job.name] = token
            activeTasks[job.name] = task
        }
    }

    nonisolated private static func make(url: URL, trackID: CMPersistentTrackID, duration: Double) async -> [Frame] {
        guard !Task.isCancelled else { return [] }
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTrack(withTrackID: trackID) else { return [] }
        // A composition with only the chosen track, so the generator does not
        // draw the other video track over it.
        let composition = AVMutableComposition()
        guard let range = try? await track.load(.timeRange),
              let target = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              (try? target.insertTimeRange(range, of: track, at: .zero)) != nil else { return [] }
        let generator = AVAssetImageGenerator(asset: composition)
        generator.maximumSize = CGSize(width: 240, height: 136)
        // Nearest keyframe is close enough and much cheaper than exact frames.
        generator.requestedTimeToleranceBefore = CMTime(seconds: 1, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 1, preferredTimescale: 600)
        let count = max(2, min(12, Int(duration / 1.5)))
        let times = (0..<count).map { CMTime(seconds: duration * (Double($0) + 0.5) / Double(count), preferredTimescale: 600) }
        var frames: [Frame] = []
        for await result in generator.images(for: times) {
            if Task.isCancelled { return [] }
            if case .success(let requested, let image, _) = result {
                frames.append(Frame(time: requested.seconds, image: image))
            }
        }
        return frames.sorted { $0.time < $1.time }
    }
}
