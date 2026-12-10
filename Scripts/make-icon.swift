// Draws MacMTP's app icon and packs it as an .icns.
//
// The picture is flat and deliberate, on Apple's macOS icon grid: an 824×824 rounded square
// centred on a 1024 canvas, a blue gradient, and white glyphs — a phone on the left, a laptop
// on the right, and two arrows between them, one each way.
//
// Usage: swift Scripts/make-icon.swift [ICONSET-DIRECTORY]
//
// Writes the iconset's PNGs to the directory (default .build/iconset), then packs
// Resources/MacMTP.icns with iconutil. Passing a directory keeps the packing out, so a
// preview can be drawn without touching the repository.

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// iconutil insists the folder be named *.iconset.
let iconsetDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ".build/AppIcon.iconset"
let pack = CommandLine.arguments.count <= 1

let canvas: CGFloat = 1024
// Apple's macOS icon grid: the shape is 824×824, centred, with this corner radius.
let shape = CGRect(x: 100, y: 100, width: 824, height: 824)
let corner: CGFloat = 185

func color(_ hex: UInt32) -> CGColor {
    CGColor(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
}
let white = color(0xFFFFFF)
let screen = color(0x0D47A6)   // the deep blue inside the phone and the laptop

func rounded(_ rect: CGRect, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

func fill(_ ctx: CGContext, _ path: CGPath, _ color: CGColor) {
    ctx.setFillColor(color)
    ctx.addPath(path)
    ctx.fillPath()
}

func arrowHead(_ ctx: CGContext, tip: CGPoint, base: CGPoint, halfHeight: CGFloat) {
    let path = CGMutablePath()
    path.move(to: CGPoint(x: base.x, y: base.y - halfHeight))
    path.addLine(to: CGPoint(x: tip.x, y: base.y))
    path.addLine(to: CGPoint(x: base.x, y: base.y + halfHeight))
    path.closeSubpath()
    fill(ctx, path, white)
}

func draw(in ctx: CGContext) {
    // The rounded square, light at the top and deep at the bottom.
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let gradient = CGGradient(colorsSpace: space, colors: [color(0x5E9FFF), color(0x0A54D6)] as CFArray, locations: [0, 1])!
    ctx.saveGState()
    ctx.addPath(rounded(shape, corner))
    ctx.clip()
    ctx.drawLinearGradient(gradient, start: CGPoint(x: 512, y: shape.minY), end: CGPoint(x: 512, y: shape.maxY), options: [])
    ctx.restoreGState()

    // The phone, left: body, screen, home bar, speaker.
    fill(ctx, rounded(CGRect(x: 190, y: 340, width: 150, height: 380), 30), white)
    fill(ctx, rounded(CGRect(x: 206, y: 366, width: 118, height: 328), 20), screen)
    fill(ctx, rounded(CGRect(x: 243, y: 382, width: 44, height: 10), 5), white)
    fill(ctx, rounded(CGRect(x: 252, y: 700, width: 26, height: 9), 4.5), white)

    // The laptop, right: screen frame, screen, base.
    fill(ctx, rounded(CGRect(x: 495, y: 358, width: 340, height: 250), 20), white)
    fill(ctx, rounded(CGRect(x: 511, y: 374, width: 308, height: 218), 12), screen)
    fill(ctx, rounded(CGRect(x: 465, y: 330, width: 400, height: 28), 14), white)

    // An arrow each way between them.
    fill(ctx, rounded(CGRect(x: 360, y: 468, width: 70, height: 24), 12), white)
    arrowHead(ctx, tip: CGPoint(x: 455, y: 480), base: CGPoint(x: 432, y: 480), halfHeight: 20)
    fill(ctx, rounded(CGRect(x: 365, y: 400, width: 60, height: 24), 12), white)
    arrowHead(ctx, tip: CGPoint(x: 345, y: 412), base: CGPoint(x: 368, y: 412), halfHeight: 20)
}

func render(size: Int, name: String) {
    let context = CGContext(
        data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    context.scaleBy(x: CGFloat(size) / canvas, y: CGFloat(size) / canvas)
    draw(in: context)
    let image = context.makeImage()!
    let url = URL(fileURLWithPath: iconsetDir).appendingPathComponent(name)
    let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, image, nil)
    CGImageDestinationFinalize(destination)
}

try? FileManager.default.createDirectory(atPath: iconsetDir, withIntermediateDirectories: true)
let sizes: [(size: Int, name: String)] = [
    (16, "icon_16x16.png"), (32, "icon_16x16@2x.png"), (32, "icon_32x32.png"), (64, "icon_32x32@2x.png"),
    (128, "icon_128x128.png"), (256, "icon_128x128@2x.png"), (256, "icon_256x256.png"), (512, "icon_256x256@2x.png"),
    (512, "icon_512x512.png"), (1024, "icon_512x512@2x.png"),
]
for entry in sizes {
    render(size: entry.size, name: entry.name)
}
print("Wrote \(sizes.count) PNGs to \(iconsetDir)/")

if pack {
    try? FileManager.default.createDirectory(atPath: "Resources", withIntermediateDirectories: true)
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    task.arguments = ["-c", "icns", iconsetDir, "-o", "Resources/MacMTP.icns"]
    try task.run()
    task.waitUntilExit()
    guard task.terminationStatus == 0 else {
        print("iconutil failed")
        exit(1)
    }
    print("Packed Resources/MacMTP.icns")
}
