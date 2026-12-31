import ColorPipeline
import CoreGraphics
import Foundation
import SwiftUI

/// How many of a photo's pixels fall at each level, 0 to 255, in each
/// channel, as displayed: Display P3 with its sRGB curve, the way the
/// pipeline writes the photo out.
struct Histogram: Equatable, Sendable {
    static let levels = 256
    var red = [UInt32](repeating: 0, count: levels)
    var green = [UInt32](repeating: 0, count: levels)
    var blue = [UInt32](repeating: 0, count: levels)

    /// From a render: 16 bits a channel, interleaved RGB.
    init(_ image: RenderedImage) {
        image.pixels.withUnsafeBufferPointer { p in
            var i = 0
            while i + 2 < p.count {
                red[Int(p[i] >> 8)] += 1
                green[Int(p[i + 1] >> 8)] += 1
                blue[Int(p[i + 2] >> 8)] += 1
                i += 3
            }
        }
    }

    /// From any image, drawn small in Display P3 first.
    init?(_ image: CGImage, longEdge: Int = 400) {
        let scale = min(1, Double(longEdge) / Double(max(image.width, image.height)))
        let w = max(1, Int(Double(image.width) * scale)), h = max(1, Int(Double(image.height) * scale))
        guard let space = CGColorSpace(name: CGColorSpace.displayP3),
              let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let data = context.data
        else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let p = data.bindMemory(to: UInt8.self, capacity: w * h * 4)
        for i in stride(from: 0, to: w * h * 4, by: 4) {
            red[Int(p[i])] += 1
            green[Int(p[i + 1])] += 1
            blue[Int(p[i + 2])] += 1
        }
    }

    /// The tallest bar, leaving out pure black and pure white: a clipped
    /// sky or shadow would otherwise flatten everything else.
    var peak: UInt32 {
        max(1, (1..<(Self.levels - 1)).map { max(red[$0], green[$0], blue[$0]) }.max() ?? 1)
    }
}

/// The selected photo's histogram is worked out from a small render of it,
/// as edited, off the main thread: one at a time, and once one is done the
/// latest settings go next, so it keeps up with a slider without queueing
/// every step. Without the raw open (in the grid) it comes from the
/// thumbnail.
extension DevelopModel {
    nonisolated static let histogramQueue = DispatchQueue(label: "cross-process.histogram", qos: .userInitiated)
    nonisolated static let histogramLongEdge = 400

    func scheduleHistogram() {
        histogramWanted = true
        if !histogramBusy { runHistogram() }
    }

    private func runHistogram() {
        histogramWanted = false
        guard let url = selection else {
            histogram = nil
            return
        }
        histogramBusy = true
        let settings = currentEdits.developSettings(for: url)
        if let session {
            Self.histogramQueue.async {
                let result = autoreleasepool {
                    (try? session.thumbnail(settings: settings, longEdge: Self.histogramLongEdge))
                        .map { Histogram($0.upright().cropped(settings.crop)) }
                }
                Task { @MainActor in self.finishHistogram(result, for: url) }
            }
        } else {
            Task {
                let image = await Thumbnails.shared.image(for: url)
                let result = await Task.detached(priority: .userInitiated) {
                    image.flatMap { Histogram($0, longEdge: Self.histogramLongEdge) }
                }.value
                self.finishHistogram(result, for: url)
            }
        }
    }

    private func finishHistogram(_ result: Histogram?, for url: URL) {
        histogramBusy = false
        if selection == url, let result { histogram = result }
        if histogramWanted { runHistogram() }
    }
}

/// Red, green and blue drawn over each other: where all three overlap the
/// graph is white, as in other photo apps.
struct HistogramView: View {
    let histogram: Histogram?

    var body: some View {
        Canvas { context, size in
            guard let h = histogram else { return }
            let peak = Double(h.peak)
            context.blendMode = .plusLighter
            for (bins, color) in [(h.red, Self.red), (h.green, Self.green), (h.blue, Self.blue)] {
                context.fill(Self.shape(bins, peak: peak, in: size), with: .color(color.opacity(0.75)))
            }
        }
        .frame(height: 72)
        .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 4))
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .overlay {
            if histogram == nil { LoadingDots(size: 12) }
        }
        .accessibilityLabel("Histogram")
    }

    // Purer than the system's red, green and blue (which lean toward
    // pastel), so the channels read clearly; together they still add to white.
    private static let red = Color(red: 1, green: 0.16, blue: 0.13)
    private static let green = Color(red: 0.12, green: 0.92, blue: 0.25)
    private static let blue = Color(red: 0.05, green: 0.42, blue: 1)

    private static func shape(_ bins: [UInt32], peak: Double, in size: CGSize) -> Path {
        var path = Path()
        let step = size.width / Double(bins.count - 1)
        path.move(to: CGPoint(x: 0, y: size.height))
        for (i, count) in bins.enumerated() {
            let height = min(1, Double(count) / peak) * size.height
            path.addLine(to: CGPoint(x: Double(i) * step, y: size.height - height))
        }
        path.addLine(to: CGPoint(x: size.width, y: size.height))
        path.closeSubpath()
        return path
    }
}
