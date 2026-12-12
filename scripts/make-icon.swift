// Turns the square logo artwork (on a transparent background) into the app icon:
// finds the rounded square, cuts it out with a transparent corner mask and
// places it on Apple's 1024 px icon grid (824 px body, 100 px margin).
// Usage: swift scripts/make-icon.swift <logo.png> <out.iconset folder>
import AppKit
import CoreGraphics

let args = CommandLine.arguments
guard args.count == 3,
      let source = NSImage(contentsOfFile: args[1])?.cgImage(forProposedRect: nil, context: nil, hints: nil)
else { fatalError("usage: make-icon <logo.png> <out.iconset>") }

// Read pixels as RGBA to find the bounds of everything that is mostly opaque.
let w = source.width, h = source.height
var pixels = [UInt8](repeating: 0, count: w * h * 4)
let rgb = CGColorSpaceCreateDeviceRGB()
let reader = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                       space: rgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
reader.draw(source, in: CGRect(x: 0, y: 0, width: w, height: h))
var minX = w, minY = h, maxX = 0, maxY = 0
for y in 0..<h {
    for x in 0..<w {
        let i = (y * w + x) * 4
        if pixels[i + 3] > 128 {
            minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
        }
    }
}
let side = max(maxX - minX, maxY - minY) + 1
let crop = CGRect(x: minX, y: minY, width: side, height: side)
print("artwork bounds: \(crop)")

// Corner radius of the artwork's own rounded square (~22% of its side).
func render(size: Int) -> CGImage {
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                        space: rgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.interpolationQuality = .high
    let body = CGFloat(size) * 824 / 1024
    let origin = (CGFloat(size) - body) / 2
    let rect = CGRect(x: origin, y: origin, width: body, height: body)
    ctx.addPath(CGPath(roundedRect: rect.insetBy(dx: body * 0.004, dy: body * 0.004),
                       cornerWidth: body * 0.22, cornerHeight: body * 0.22, transform: nil))
    ctx.clip()
    // CGImage cropping uses top-left origin rows, matching the pixel scan above.
    let cut = source.cropping(to: crop)!
    ctx.draw(cut, in: rect)
    return ctx.makeImage()!
}

let out = URL(fileURLWithPath: args[2])
try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = scale == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
        let rep = NSBitmapImageRep(cgImage: render(size: base * scale))
        try rep.representation(using: .png, properties: [:])!.write(to: out.appendingPathComponent(name))
    }
}
print("wrote \(out.path)")
