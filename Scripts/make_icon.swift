// Draws Assets/AppIcon.icns. `make icon` runs it; the result is checked in so a build needs no
// drawing step. Assets/Logo.svg is the same geometry for everything that isn't the app bundle:
// change both together.
//
//     swift Scripts/make_icon.swift <out.iconset>

import AppKit

let canvas: CGFloat = 1024

func hex(_ value: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255, alpha: alpha)
}

/// Rects are in the SVG's coordinates: origin top left, 1024 units across.
func rounded(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> CGPath {
    CGPath(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerWidth: r, cornerHeight: r, transform: nil)
}

func fill(_ ctx: CGContext, _ path: CGPath, _ color: CGColor) {
    ctx.addPath(path)
    ctx.setFillColor(color)
    ctx.fillPath()
}

func fill(_ ctx: CGContext, _ path: CGPath, top: CGColor, bottom: CGColor, from y0: CGFloat, to y1: CGFloat) {
    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()
    let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [top, bottom] as CFArray,
                              locations: [0, 1])!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: y0), end: CGPoint(x: 0, y: y1), options: [])
    ctx.restoreGState()
}

func draw(pixels: Int) -> Data {
    let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let scale = CGFloat(pixels) / canvas
    ctx.translateBy(x: 0, y: CGFloat(pixels))
    ctx.scaleBy(x: scale, y: -scale)

    let tile = rounded(100, 100, 824, 824, 185)
    ctx.saveGState()
    // The shadow offset is in device space, where y points up.
    ctx.setShadow(offset: CGSize(width: 0, height: -12 * scale), blur: 28 * scale, color: hex(0x000000, 0.28))
    fill(ctx, tile, hex(0x14935A))
    ctx.restoreGState()
    fill(ctx, tile, top: hex(0x45DB8F), bottom: hex(0x14935A), from: 100, to: 924)

    ctx.saveGState()
    ctx.addPath(tile)
    ctx.clip()
    fill(ctx, CGPath(rect: CGRect(x: 498, y: 770, width: 28, height: 170), transform: nil), hex(0xFFFFFF))
    fill(ctx, rounded(474, 716, 76, 72, 14), hex(0xFFFFFF))
    fill(ctx, rounded(337, 196, 350, 540, 64), top: hex(0xFFFFFF), bottom: hex(0xE2F3E9), from: 196, to: 736)
    fill(ctx, rounded(363, 222, 298, 488, 40), top: hex(0x143D28), bottom: hex(0x0A2117), from: 222, to: 710)
    fill(ctx, rounded(417, 380, 92, 48, 12), hex(0x2FC77C))
    fill(ctx, rounded(417, 404, 190, 141, 12), hex(0x2FC77C))
    fill(ctx, rounded(417, 428, 190, 117, 12), hex(0x7BE8AE))
    ctx.restoreGState()

    let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
    return rep.representation(using: .png, properties: [:])!
}

let out = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.iconset")
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
    for factor in [1, 2] {
        let name = factor == 1 ? "icon_\(points)x\(points).png" : "icon_\(points)x\(points)@2x.png"
        try draw(pixels: points * factor).write(to: out.appendingPathComponent(name))
    }
}
