// Pilot: join a clip N times into one composition and export it re-encoded,
// timing the export. Usage: join <clip> <times> <out.mp4>
import AVFoundation

let args = CommandLine.arguments
let clip = AVURLAsset(url: URL(fileURLWithPath: args[1]))
let times = Int(args[2]) ?? 3
let out = URL(fileURLWithPath: args[3])
try? FileManager.default.removeItem(at: out)

let composition = AVMutableComposition()
let duration = try await clip.load(.duration)
for _ in 0..<times {
    try composition.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: clip, at: composition.duration)
}
guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPreset1920x1080) else { fatalError("no export session") }
let start = Date()
try await export.export(to: out, as: .mp4)
let took = Date().timeIntervalSince(start)
print(String(format: "joined %.1f s of video in %.2f s (%.0fx real time)", composition.duration.seconds, took, composition.duration.seconds / took))
