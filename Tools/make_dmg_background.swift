// Draws the disk image window's background: a light field with an arrow from
// where the app sits to where the Applications shortcut sits, and a line of
// instruction under them. Writes it at 1x and 2x; Tools/make_dmg.sh joins
// the two into one TIFF so Finder picks the sharp one on a Retina screen.
//
//     swift Tools/make_dmg_background.swift background.png background@2x.png
//
// The layout must match make_dmg.sh: a 640 × 400 point window, icons centred
// at x 170 and 470, y 190 (from the top).

import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let width: CGFloat = 640, height: CGFloat = 400
let appX: CGFloat = 170, linkX: CGFloat = 470, iconY: CGFloat = 190

func render(scale: CGFloat, to path: String) {
    let w = Int(width * scale), h = Int(height * scale)
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                              space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { fatalError("no context") }
    // Points, y down.
    ctx.scaleBy(x: scale, y: -scale)
    ctx.translateBy(x: 0, y: -height)

    // Light, so Finder's labels can be read: on a picture it draws them
    // black, whatever the system appearance. A little darker at the bottom.
    let gradient = CGGradient(colorsSpace: space, colors: [
        CGColor(srgbRed: 0.97, green: 0.97, blue: 0.97, alpha: 1),
        CGColor(srgbRed: 0.90, green: 0.90, blue: 0.91, alpha: 1),
    ] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: height), options: [])

    // The arrow, between the two icons (128 points wide, so it starts and
    // ends clear of them).
    let start = appX + 92, end = linkX - 92
    ctx.setStrokeColor(CGColor(gray: 0, alpha: 0.4))
    ctx.setLineWidth(3)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.setLineDash(phase: 0, lengths: [0.01, 9])
    ctx.move(to: CGPoint(x: start, y: iconY))
    ctx.addLine(to: CGPoint(x: end - 10, y: iconY))
    ctx.strokePath()
    ctx.setLineDash(phase: 0, lengths: [])
    ctx.move(to: CGPoint(x: end - 12, y: iconY - 11))
    ctx.addLine(to: CGPoint(x: end, y: iconY))
    ctx.addLine(to: CGPoint(x: end - 12, y: iconY + 11))
    ctx.strokePath()

    // The instruction, drawn with AppKit (which wants y up).
    let text = "Drag Cross Process to Applications to install it."
    let attributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 13, weight: .regular),
        .foregroundColor: NSColor(white: 0, alpha: 0.5),
    ]
    let line = NSAttributedString(string: text, attributes: attributes)
    ctx.saveGState()
    ctx.translateBy(x: 0, y: height)
    ctx.scaleBy(x: 1, y: -1)
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
    let size = line.size()
    line.draw(at: NSPoint(x: (width - size.width) / 2, y: 62))
    NSGraphicsContext.current = nil
    ctx.restoreGState()

    guard let image = ctx.makeImage(),
          let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL,
                                                     UTType.png.identifier as CFString, 1, nil)
    else { fatalError("can't write \(path)") }
    // Tagged with its density so the joined TIFF knows which is which.
    let dpi = 72 * scale
    CGImageDestinationAddImage(dest, image, [kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi] as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { fatalError("can't write \(path)") }
}

let args = CommandLine.arguments
guard args.count == 3 else { fatalError("usage: make_dmg_background.swift out.png out@2x.png") }
render(scale: 1, to: args[1])
render(scale: 2, to: args[2])
