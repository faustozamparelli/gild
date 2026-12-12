import AVFoundation
import Observation

/// Small pictures along each recorded file for the timeline: up to 12 per
/// file (screen if it has one, else the camera), made once per file at low
/// priority after the clip is finished, and kept in memory.
@MainActor
@Observable
final class Thumbnails {
    struct Frame {
        var time: Double
        var image: CGImage
    }

    /// By file path (file names repeat across projects).
    private(set) var frames: [String: [Frame]] = [:]
    @ObservationIgnored private var pending: Set<String> = []

    /// Starts making pictures for `clip` if it has none yet.
    func request(_ clip: Clip, url: URL) {
        let name = url.path
        guard clip.status == .complete, frames[name] == nil, !pending.contains(name) else { return }
        pending.insert(name)
        let role: TrackRole = clip.hasScreen ? .screen : .camera
        let trackID = CMPersistentTrackID((clip.tracks.firstIndex(of: role) ?? 0) + 1)
        let duration = clip.duration
        let mirrored = role == .camera
        Task.detached(priority: .utility) {
            let made = await Self.make(url: url, trackID: trackID, duration: duration, mirrored: mirrored)
            await MainActor.run {
                self.pending.remove(name)
                self.frames[name] = made
            }
        }
    }

    func removeAll() {
        frames = [:]
        pending = []
    }

    /// The picture of the file at `url` closest to file time `time`.
    func image(for url: URL, at time: Double) -> CGImage? {
        frames[url.path]?.min { abs($0.time - time) < abs($1.time - time) }?.image
    }

    nonisolated private static func make(url: URL, trackID: CMPersistentTrackID, duration: Double, mirrored: Bool) async -> [Frame] {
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
            if case .success(let requested, let image, _) = result {
                frames.append(Frame(time: requested.seconds, image: mirrored ? mirror(image) : image))
            }
        }
        return frames.sorted { $0.time < $1.time }
    }

    nonisolated private static func mirror(_ image: CGImage) -> CGImage {
        guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)
        else { return image }
        context.translateBy(x: CGFloat(image.width), y: 0)
        context.scaleBy(x: -1, y: 1)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage() ?? image
    }
}
