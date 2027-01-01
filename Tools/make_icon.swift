// Makes the app icon: from an image when one is given (square, edge to
// edge, as Icon Composer takes it), else the drawing below, a 35mm film
// canister in white outline with its leader out, on black, drawn at each
// size. Writes an .iconset and turns it into an .icns with iconutil.
//
// An image is set in the macOS icon shape, inset with a shadow, as macOS
// 11 to 15 show app icons: they don't round an icon themselves, so an
// edge-to-edge square would show square. (macOS 26 and later round it, from
// the Assets.car that Tools/build_app.sh compiles from the same image.)
// Given a rounded version too (its shape edge to edge, the corners
// transparent), that is inset as it is drawn, with the shadow following it,
// in place of the square clipped to Apple's shape.
//
//     swift Tools/make_icon.swift AppIcon.icns [Tools/AppIcon.png [Tools/AppIcon-rounded.png]]

import AppKit
import CoreGraphics
import SwiftUI

let output = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.icns")
let source: CGImage? = CommandLine.arguments.count > 2
    ? NSImage(contentsOfFile: CommandLine.arguments[2])?.cgImage(forProposedRect: nil, context: nil, hints: nil)
    : nil
if CommandLine.arguments.count > 2, source == nil { fatalError("can't read \(CommandLine.arguments[2])") }
let rounded: CGImage? = CommandLine.arguments.count > 3
    ? NSImage(contentsOfFile: CommandLine.arguments[3])?.cgImage(forProposedRect: nil, context: nil, hints: nil)
    : nil
if CommandLine.arguments.count > 3, rounded == nil { fatalError("can't read \(CommandLine.arguments[3])") }

/// The drawing, on a 1024-point canvas with y down.
func draw(in ctx: CGContext, pixels: Int) {
    let s = CGFloat(pixels) / 1024
    ctx.scaleBy(x: s, y: -s)
    ctx.translateBy(x: 0, y: -1024)

    // The macOS icon shape: a rounded square inset from the canvas edge.
    let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
    ctx.addPath(CGPath(roundedRect: tile, cornerWidth: 185, cornerHeight: 185, transform: nil))
    ctx.setFillColor(CGColor(gray: 0, alpha: 1))
    ctx.fillPath()

    // Lines stay at least a pixel wide at the smallest sizes.
    let line = max(26, 1.0 / s)
    ctx.setStrokeColor(CGColor(gray: 1, alpha: 1))
    ctx.setLineWidth(line)
    ctx.setLineJoin(.round)
    ctx.setLineCap(.round)
    let detailed = pixels >= 128

    // Centered as a whole: canister plus leader.
    ctx.translateBy(x: -52, y: 4)

    // The spool's end, standing out of the top cap.
    ctx.stroke(CGRect(x: 392, y: 236, width: 76, height: 44))
    // Caps, a little wider than the body.
    ctx.addPath(CGPath(roundedRect: CGRect(x: 292, y: 280, width: 276, height: 52), cornerWidth: 14, cornerHeight: 14, transform: nil))
    ctx.addPath(CGPath(roundedRect: CGRect(x: 292, y: 716, width: 276, height: 52), cornerWidth: 14, cornerHeight: 14, transform: nil))
    ctx.strokePath()
    // The body between them.
    ctx.move(to: CGPoint(x: 312, y: 332)); ctx.addLine(to: CGPoint(x: 312, y: 716))
    ctx.move(to: CGPoint(x: 548, y: 332)); ctx.addLine(to: CGPoint(x: 548, y: 716))
    ctx.strokePath()

    // The leader, out of the felt-lined slot at the right: full width at
    // first, then cut down to the narrow tongue with its rounded end.
    let top: CGFloat = 372, bottom: CGFloat = 676, tongueTop: CGFloat = 520
    let leader = CGMutablePath()
    leader.move(to: CGPoint(x: 548, y: top))
    leader.addLine(to: CGPoint(x: 640, y: top))
    leader.addCurve(to: CGPoint(x: 724, y: tongueTop),
                    control1: CGPoint(x: 690, y: top), control2: CGPoint(x: 676, y: tongueTop))
    leader.addLine(to: CGPoint(x: 790, y: tongueTop))
    leader.addArc(tangent1End: CGPoint(x: 836, y: tongueTop), tangent2End: CGPoint(x: 836, y: bottom), radius: 40)
    leader.addLine(to: CGPoint(x: 836, y: bottom - 40))
    leader.addArc(tangent1End: CGPoint(x: 836, y: bottom), tangent2End: CGPoint(x: 548, y: bottom), radius: 40)
    leader.addLine(to: CGPoint(x: 548, y: bottom))
    ctx.addPath(leader)
    ctx.strokePath()

    // Sprocket holes along the edges, where there's room for them to read.
    if detailed {
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        func hole(_ x: CGFloat, _ y: CGFloat) {
            ctx.addPath(CGPath(roundedRect: CGRect(x: x, y: y, width: 26, height: 34), cornerWidth: 6, cornerHeight: 6, transform: nil))
        }
        for x in stride(from: 576 as CGFloat, through: 630, by: 46) { hole(x, top + 30) }
        for x in stride(from: 576 as CGFloat, through: 760, by: 46) { hole(x, bottom - 64) }
        ctx.fillPath()
    }
}

func png(pixels: Int) -> Data {
    let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    if let rounded {
        // The rounded art as drawn, on the same grid; its own alpha casts the shadow.
        let s = CGFloat(pixels) / 1024
        let tile = CGRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s)
        ctx.interpolationQuality = .high
        ctx.setShadow(offset: CGSize(width: 0, height: -10 * s), blur: 20 * s,
                      color: CGColor(gray: 0, alpha: 0.35))
        ctx.draw(rounded, in: tile)
    } else if let source {
        // Apple's grid: an 824-point rounded square, centred on the
        // 1024-point canvas, its corners continuous, a soft shadow below.
        let s = CGFloat(pixels) / 1024
        let tile = CGRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s)
        let shape = RoundedRectangle(cornerRadius: 185.4 * s, style: .continuous).path(in: tile).cgPath
        ctx.interpolationQuality = .high
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -10 * s), blur: 20 * s,
                      color: CGColor(gray: 0, alpha: 0.35))
        ctx.addPath(shape)
        ctx.setFillColor(CGColor(gray: 0, alpha: 1))
        ctx.fillPath()
        ctx.restoreGState()
        ctx.addPath(shape)
        ctx.clip()
        ctx.draw(source, in: tile)
    } else {
        draw(in: ctx, pixels: pixels)
    }
    let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
    return rep.representation(using: .png, properties: [:])!
}

let iconset = output.deletingPathExtension().appendingPathExtension("iconset")
try? FileManager.default.removeItem(at: iconset)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    try png(pixels: size).write(to: iconset.appendingPathComponent("icon_\(size)x\(size).png"))
    try png(pixels: size * 2).write(to: iconset.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset.path, "-o", output.path]
try iconutil.run()
iconutil.waitUntilExit()
guard iconutil.terminationStatus == 0 else { fatalError("iconutil failed") }
print("wrote \(output.path)")
