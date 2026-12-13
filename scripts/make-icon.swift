// Turns the transparent square logo artwork into the macOS app icon on Apple's
// 1024 px icon grid (824 px body, 100 px transparent margin) without clipping
// the gold border or its corners.
// Usage: swift scripts/make-icon.swift <logo.png> <out.iconset folder>
import AppKit
import CoreGraphics

let args = CommandLine.arguments
guard args.count == 3,
      let source = NSImage(contentsOfFile: args[1])?.cgImage(forProposedRect: nil, context: nil, hints: nil)
else { fatalError("usage: make-icon <logo.png> <out.iconset>") }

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
        if pixels[i + 3] > 16 {
            minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
        } else {
            pixels[i] = 0; pixels[i + 1] = 0; pixels[i + 2] = 0; pixels[i + 3] = 0
        }
    }
}

let cleanedFull = reader.makeImage()!
let side = max(maxX - minX, maxY - minY) + 1
let crop = CGRect(x: minX, y: minY, width: side, height: side)
let croppedArtwork = cleanedFull.cropping(to: crop)!
print("artwork bounds: \(crop)")

// Border geometry measured from the artwork, for the small sizes below. A
// rounded corner of radius r is first reached along the diagonal at
// r * (1 - 1/sqrt 2) from the corner.
let cw = croppedArtwork.width
var cropPixels = [UInt8](repeating: 0, count: cw * cw * 4)
let cropReader = CGContext(data: &cropPixels, width: cw, height: cw, bitsPerComponent: 8, bytesPerRow: cw * 4,
                           space: rgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
cropReader.draw(croppedArtwork, in: CGRect(x: 0, y: 0, width: cw, height: cw))
let diagonal = (0..<cw / 2).first { cropPixels[($0 * cw + $0) * 4 + 3] > 128 } ?? cw / 20
let cornerFraction = CGFloat(diagonal) / (1 - 1 / 2.squareRoot()) / CGFloat(cw)
// Buffer row 0 is the top of the image. The top edge is a highlight and the
// bottom edge a shadow, so the ring uses their average: a mid gold.
let edge = max(2, cw / 200)
let top = ((edge * cw + cw / 2) * 4), bottom = (((cw - 1 - edge) * cw + cw / 2) * 4)
func mid(_ c: Int) -> CGFloat { (CGFloat(cropPixels[top + c]) + CGFloat(cropPixels[bottom + c])) / 510 }
let gold = CGColor(red: mid(0), green: mid(1), blue: mid(2), alpha: 1)
print("corner radius \(cornerFraction) of the body, border gold \(gold.components ?? [])")

func render(size: Int) -> CGImage {
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                        space: rgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.interpolationQuality = .high
    let body = CGFloat(size) * 824 / 1024
    let origin = (CGFloat(size) - body) / 2
    ctx.draw(croppedArtwork, in: CGRect(x: origin, y: origin, width: body, height: body))
    // Below 128 px the thin shaded ring of the artwork breaks up at the
    // corners; redraw it as one crisp, continuous gold line.
    if size < 128 {
        let line = max(1, (CGFloat(size) / 22).rounded(.down))
        let rect = CGRect(x: origin, y: origin, width: body, height: body).insetBy(dx: line / 2, dy: line / 2)
        let radius = body * cornerFraction
        ctx.setStrokeColor(gold)
        ctx.setLineWidth(line)
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
        ctx.strokePath()
    }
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
