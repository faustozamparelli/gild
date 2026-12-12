// Pilot: print each file's tracks, duration and creation date.
// Usage: probe <file>...
import AVFoundation

for path in CommandLine.arguments.dropFirst() {
    let asset = AVURLAsset(url: URL(fileURLWithPath: path))
    let duration = try await asset.load(.duration).seconds
    let created = try await asset.load(.creationDate)
    let date = try await created?.load(.dateValue)
    print("\(path.split(separator: "/").last!): \(String(format: "%.3f", duration)) s, created \(date.map { "\($0.timeIntervalSince1970)" } ?? "?")")
    for track in try await asset.load(.tracks) {
        let range = try await track.load(.timeRange)
        let size = try await track.load(.naturalSize)
        let rate = try await track.load(.nominalFrameRate)
        print("  \(track.mediaType.rawValue) start \(String(format: "%.3f", range.start.seconds)) len \(String(format: "%.3f", range.duration.seconds)) \(track.mediaType == .video ? "\(Int(size.width))x\(Int(size.height)) \(rate) fps" : "")")
    }
}
