// Renders the tvOS app icon layers and Top Shelf images into Sources/Resources/Assets.xcassets.
// Usage: swift Scripts/generate_app_icon.swift   (from the repository root)
//
// Three parallax layers:
// - Back: Jellyfin purple-to-blue diagonal
// - Middle: white rounded-square tile with a soft ambient shadow
// - Front: crisp dark rounded play triangle, optically centred inside the tile
import AppKit
import CoreGraphics
import CoreText
import Foundation

let root = URL(fileURLWithPath: "Sources/Resources/Assets.xcassets", isDirectory: true)
let brand = root.appendingPathComponent("App Icon & Top Shelf Image.brandassets", isDirectory: true)
let info: [String: Any] = ["author": "xcode", "version": 1]
let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

func writeJSON(_ object: [String: Any], to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    try data.write(to: url)
}

func render(width: Int, height: Int, opaque: Bool, _ draw: (CGContext, CGSize) -> Void) -> Data {
    let alpha: CGImageAlphaInfo = opaque ? .noneSkipLast : .premultipliedLast
    let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                        space: sRGB, bitmapInfo: alpha.rawValue)!
    draw(ctx, CGSize(width: width, height: height))
    let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
    return rep.representation(using: .png, properties: [:])!
}

/// Deep midnight-indigo backdrop with a soft slate-indigo glow near the upper centre.
func drawBackground(_ ctx: CGContext, _ size: CGSize) {
    // Jellyfin's purple-to-blue, deepened so the white tile and Liquid Glass sit on it calmly.
    let colors = [
        CGColor(srgbRed: 0.416, green: 0.212, blue: 0.537, alpha: 1),
        CGColor(srgbRed: 0.188, green: 0.180, blue: 0.459, alpha: 1),
        CGColor(srgbRed: 0.000, green: 0.380, blue: 0.588, alpha: 1),
    ] as CFArray
    let gradient = CGGradient(colorsSpace: sRGB, colors: colors, locations: [0, 0.5, 1])!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: size.height), end: CGPoint(x: size.width, y: 0),
                           options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}

/// Centred square frame for the white tile (50% of icon height, matching the original play icon).
func tileFrame(in size: CGSize, scale: CGFloat = 0.50) -> CGRect {
    let side = size.height * scale
    return CGRect(x: (size.width - side) / 2, y: (size.height - side) / 2, width: side, height: side)
}

func drawTile(_ ctx: CGContext, in frame: CGRect, withShadow: Bool = true) {
    let radius = frame.width * 0.26
    let path = CGPath(roundedRect: frame, cornerWidth: radius, cornerHeight: radius, transform: nil)
    ctx.saveGState()
    if withShadow {
        ctx.setShadow(offset: CGSize(width: 0, height: -frame.height * 0.045),
                      blur: frame.height * 0.12,
                      color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.35))
    }
    ctx.addPath(path)
    ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    ctx.fillPath()
    ctx.restoreGState()
}

/// Rounded equilateral-style play triangle optically centred inside `tileFrame`.
func drawPlayGlyph(_ ctx: CGContext, in frame: CGRect) {
    let s = frame.width
    // Optical centre nudged slightly right (+0.032s) so the triangle reads centred inside the tile.
    let cx = frame.midX + s * 0.032
    let cy = frame.midY
    let halfH = s * 0.215
    let leftX = cx - s * 0.195
    let rightX = cx + s * 0.195
    let p1 = CGPoint(x: leftX, y: cy + halfH)
    let p2 = CGPoint(x: rightX, y: cy)
    let p3 = CGPoint(x: leftX, y: cy - halfH)
    let cornerRadius = s * 0.036

    let path = CGMutablePath()
    let mid13 = CGPoint(x: (p1.x + p3.x) / 2, y: (p1.y + p3.y) / 2)
    path.move(to: mid13)
    path.addArc(tangent1End: p1, tangent2End: p2, radius: cornerRadius)
    path.addArc(tangent1End: p2, tangent2End: p3, radius: cornerRadius)
    path.addArc(tangent1End: p3, tangent2End: p1, radius: cornerRadius)
    path.closeSubpath()

    ctx.saveGState()
    ctx.addPath(path)
    ctx.setFillColor(CGColor(srgbRed: 0.024, green: 0.027, blue: 0.035, alpha: 1))
    ctx.fillPath()
    ctx.restoreGState()
}

func writeImageSet(_ dir: URL, name: String, base: (Int, Int), scales: [Int], opaque: Bool,
                   draw: @escaping (CGContext, CGSize) -> Void) throws {
    var images: [[String: Any]] = []
    for scale in scales {
        let file = scale == 1 ? "\(name).png" : "\(name)@\(scale)x.png"
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try render(width: base.0 * scale, height: base.1 * scale, opaque: opaque, draw).write(to: dir.appendingPathComponent(file))
        images.append(["idiom": "tv", "filename": file, "scale": "\(scale)x"])
    }
    try writeJSON(["images": images, "info": info], to: dir.appendingPathComponent("Contents.json"))
}

func writeStack(_ name: String, base: (Int, Int), scales: [Int]) throws {
    let stack = brand.appendingPathComponent("\(name).imagestack", isDirectory: true)
    let layers = ["Front", "Middle", "Back"]
    try writeJSON(["info": info, "layers": layers.map { ["filename": "\($0).imagestacklayer"] }],
                  to: stack.appendingPathComponent("Contents.json"))
    for layer in layers {
        let layerDir = stack.appendingPathComponent("\(layer).imagestacklayer", isDirectory: true)
        try writeJSON(["info": info], to: layerDir.appendingPathComponent("Contents.json"))
        try writeImageSet(layerDir.appendingPathComponent("Content.imageset", isDirectory: true),
                          name: layer.lowercased(), base: base, scales: scales, opaque: layer == "Back") { ctx, size in
            switch layer {
            case "Back": drawBackground(ctx, size)
            case "Middle": drawTile(ctx, in: tileFrame(in: size), withShadow: true)
            default: drawPlayGlyph(ctx, in: tileFrame(in: size))
            }
        }
    }
}

/// Top Shelf: the white play tile beside the app name, centred on the backdrop.
func drawTopShelf(_ ctx: CGContext, _ size: CGSize) {
    drawBackground(ctx, size)
    let tileSide = size.height * 0.27
    let nameFont = NSFont.systemFont(ofSize: size.height * 0.145, weight: .bold)
    let name = CTLineCreateWithAttributedString(NSAttributedString(
        string: "JellyTV",
        attributes: [.font: nameFont, .foregroundColor: NSColor.white, .kern: -size.height * 0.003]
    ))
    let nameWidth = CGFloat(CTLineGetTypographicBounds(name, nil, nil, nil))
    let gap = size.height * 0.075
    let total = tileSide + gap + nameWidth
    let startX = (size.width - total) / 2

    let tile = CGRect(x: startX, y: (size.height - tileSide) / 2, width: tileSide, height: tileSide)
    drawTile(ctx, in: tile, withShadow: true)
    drawPlayGlyph(ctx, in: tile)

    let baseline = size.height / 2 - nameFont.capHeight / 2
    ctx.textPosition = CGPoint(x: startX + tileSide + gap, y: baseline)
    CTLineDraw(name, ctx)
}

try? FileManager.default.removeItem(at: brand)
try writeJSON(["info": info], to: root.appendingPathComponent("Contents.json"))
try writeJSON([
    "assets": [
        ["filename": "App Icon - App Store.imagestack", "idiom": "tv", "role": "primary-app-icon", "size": "1280x768"],
        ["filename": "App Icon.imagestack", "idiom": "tv", "role": "primary-app-icon", "size": "400x240"],
        ["filename": "Top Shelf Image Wide.imageset", "idiom": "tv", "role": "top-shelf-image-wide", "size": "2320x720"],
        ["filename": "Top Shelf Image.imageset", "idiom": "tv", "role": "top-shelf-image", "size": "1920x720"],
    ],
    "info": info,
], to: brand.appendingPathComponent("Contents.json"))

try writeStack("App Icon", base: (400, 240), scales: [1, 2])
try writeStack("App Icon - App Store", base: (1280, 768), scales: [1])
for (name, base) in [("Top Shelf Image", (1920, 720)), ("Top Shelf Image Wide", (2320, 720))] {
    try writeImageSet(brand.appendingPathComponent("\(name).imageset", isDirectory: true),
                      name: "topshelf", base: base, scales: [1, 2], opaque: true, draw: drawTopShelf)
}
print("Generated the app icon and Top Shelf images.")
