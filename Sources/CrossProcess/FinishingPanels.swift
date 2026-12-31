import ColorPipeline
import SwiftUI

/// The eight hue bands of Selective Color as swatches: the chosen band is
/// ringed, and a band with changes has a dot under it.
struct ColorBandButtons: View {
    let model: DevelopModel
    @Binding var band: Int

    static let swatches: [Color] = [
        Color(red: 0.86, green: 0.22, blue: 0.2), Color(red: 0.95, green: 0.55, blue: 0.15),
        Color(red: 0.93, green: 0.82, blue: 0.2), Color(red: 0.3, green: 0.7, blue: 0.3),
        Color(red: 0.2, green: 0.75, blue: 0.8), Color(red: 0.22, green: 0.42, blue: 0.9),
        Color(red: 0.55, green: 0.3, blue: 0.85), Color(red: 0.85, green: 0.3, blue: 0.7),
    ]

    var body: some View {
        HStack(spacing: 0) {
            ForEach(ColorMixer.Band.allCases) { b in
                let i = b.rawValue
                let changed = model.colorMixer.hue[i] != 0 || model.colorMixer.saturation[i] != 0
                    || model.colorMixer.luminance[i] != 0
                Button { band = i } label: {
                    VStack(spacing: 2) {
                        Circle()
                            .fill(Self.swatches[i])
                            .frame(width: 14, height: 14)
                            .padding(2)
                            .overlay(Circle().strokeBorder(band == i ? Color.primary : .clear, lineWidth: 1.5))
                        Circle()
                            .fill(changed ? Color.secondary : .clear)
                            .frame(width: 3, height: 3)
                    }
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(b.title + (changed ? " (changed)" : ""))
            }
        }
    }
}

/// RGB, Red, Green or Blue for the tone curve, and a reset for the one shown.
struct CurveChannelButtons: View {
    let model: DevelopModel
    @Binding var channel: Int

    var body: some View {
        HStack(spacing: 2) {
            ForEach(ToneCurve.Channel.allCases) { c in
                let on = channel == c.rawValue
                let bent = !ToneCurve.isStraight(model.toneCurve[c])
                Button { channel = c.rawValue } label: {
                    Text(c.title + (bent ? "•" : ""))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(on ? Color.primary : Color.secondary)
                        .frame(maxWidth: .infinity, minHeight: 20)
                        .background(on ? Monochrome.selectedFill : .clear, in: RoundedRectangle(cornerRadius: 5))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(c == .master ? "All three channels" : "The \(c.title.lowercased()) channel")
            }
            let shown = ToneCurve.Channel(rawValue: channel) ?? .master
            Button {
                model.toneCurve[shown] = ToneCurve.straight
            } label: {
                Image(systemName: "arrow.counterclockwise")
                    .font(.system(size: 10, weight: .medium))
                    .frame(width: 22, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .disabled(ToneCurve.isStraight(model.toneCurve[shown]))
            .help("Straighten this curve")
        }
    }
}

/// A point curve to drag: click to add a point, drag one to move it, drag a
/// middle point off the box to remove it. The photo's histogram is drawn
/// faintly behind.
struct ToneCurveEditor: View {
    let model: DevelopModel
    let channel: ToneCurve.Channel

    /// The point being dragged; -1 once it has been dragged off and removed.
    @State private var dragging: Int?

    static let inset: CGFloat = 6
    static let grab: CGFloat = 12
    static let maxPoints = 16
    static let minGap = 0.02

    var body: some View {
        GeometryReader { geometry in
            let box = CGRect(origin: .zero, size: geometry.size).insetBy(dx: Self.inset, dy: Self.inset)
            let points = model.toneCurve[channel]
            Canvas { context, _ in
                context.fill(Path(roundedRect: box.insetBy(dx: -Self.inset, dy: -Self.inset), cornerRadius: 4),
                             with: .color(.black.opacity(0.3)))
                if let path = histogramPath(in: box) {
                    context.fill(path, with: .color(.white.opacity(0.08)))
                }
                var grid = Path()
                for i in 1...3 {
                    let x = box.minX + box.width * CGFloat(i) / 4, y = box.minY + box.height * CGFloat(i) / 4
                    grid.move(to: CGPoint(x: x, y: box.minY)); grid.addLine(to: CGPoint(x: x, y: box.maxY))
                    grid.move(to: CGPoint(x: box.minX, y: y)); grid.addLine(to: CGPoint(x: box.maxX, y: y))
                }
                context.stroke(grid, with: .color(.white.opacity(0.1)), lineWidth: 0.5)
                var diagonal = Path()
                diagonal.move(to: CGPoint(x: box.minX, y: box.maxY))
                diagonal.addLine(to: CGPoint(x: box.maxX, y: box.minY))
                context.stroke(diagonal, with: .color(.white.opacity(0.15)), lineWidth: 0.5)

                var curve = Path()
                let steps = 128
                for i in 0...steps {
                    let x = Double(i) / Double(steps)
                    let p = Self.place(SIMD2(x, ToneCurve.evaluate(points, at: x)), in: box)
                    if i == 0 { curve.move(to: p) } else { curve.addLine(to: p) }
                }
                context.stroke(curve, with: .color(Self.tint(channel)), lineWidth: 1.5)
                for (i, point) in points.enumerated() {
                    let p = Self.place(point, in: box)
                    let dot = Path(ellipseIn: CGRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8))
                    context.fill(dot, with: .color(i == dragging ? Self.tint(channel) : .black))
                    context.stroke(dot, with: .color(Self.tint(channel)), lineWidth: 1.5)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in self.drag(drag, in: box) }
                    .onEnded { _ in dragging = nil }
            )
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityLabel("\(channel.title) tone curve")
    }

    private func drag(_ drag: DragGesture.Value, in box: CGRect) {
        var points = model.toneCurve[channel]
        if dragging == nil {
            let start = drag.startLocation
            let near = points.indices.min { distance(points[$0], start, box) < distance(points[$1], start, box) }
            if let near, distance(points[near], start, box) <= Self.grab {
                dragging = near
            } else {
                let at = Self.value(start, in: box)
                guard points.count < Self.maxPoints,
                      points.allSatisfy({ abs($0.x - at.x) >= Self.minGap }),
                      let first = points.first, let last = points.last, at.x > first.x, at.x < last.x
                else { dragging = -1; return }
                let index = points.firstIndex { $0.x > at.x } ?? points.count
                points.insert(at, at: index)
                dragging = index
            }
        }
        guard let i = dragging, i >= 0, i < points.count else { return }
        // A middle point dragged well off the box goes.
        let off = drag.location.x < box.minX - 24 || drag.location.x > box.maxX + 24
            || drag.location.y < box.minY - 24 || drag.location.y > box.maxY + 24
        if off, i > 0, i < points.count - 1 {
            points.remove(at: i)
            dragging = -1
            model.toneCurve[channel] = points
            return
        }
        var v = Self.value(drag.location, in: box)
        let low = i > 0 ? points[i - 1].x + Self.minGap : 0
        let high = i < points.count - 1 ? points[i + 1].x - Self.minGap : 1
        v.x = min(max(v.x, low), max(low, high))
        points[i] = v
        model.toneCurve[channel] = points
    }

    private func distance(_ p: SIMD2<Double>, _ q: CGPoint, _ box: CGRect) -> CGFloat {
        let a = Self.place(p, in: box)
        return hypot(a.x - q.x, a.y - q.y)
    }

    static func place(_ p: SIMD2<Double>, in box: CGRect) -> CGPoint {
        CGPoint(x: box.minX + CGFloat(p.x) * box.width, y: box.maxY - CGFloat(p.y) * box.height)
    }

    static func value(_ q: CGPoint, in box: CGRect) -> SIMD2<Double> {
        SIMD2(min(max(Double((q.x - box.minX) / box.width), 0), 1),
              min(max(Double((box.maxY - q.y) / box.height), 0), 1))
    }

    static func tint(_ channel: ToneCurve.Channel) -> Color {
        switch channel {
        case .master: .white
        case .red: Color(red: 1, green: 0.4, blue: 0.4)
        case .green: Color(red: 0.4, green: 0.9, blue: 0.4)
        case .blue: Color(red: 0.45, green: 0.6, blue: 1)
        }
    }

    /// The photo's histogram for this channel (all three for RGB).
    private func histogramPath(in box: CGRect) -> Path? {
        guard let h = model.histogram else { return nil }
        let bins: [UInt32] = switch channel {
        case .master: (0..<Histogram.levels).map { h.red[$0] + h.green[$0] + h.blue[$0] }
        case .red: h.red
        case .green: h.green
        case .blue: h.blue
        }
        let peak = Double(max(1, bins[1..<(bins.count - 1)].max() ?? 1))
        var path = Path()
        path.move(to: CGPoint(x: box.minX, y: box.maxY))
        for (i, count) in bins.enumerated() {
            let x = box.minX + box.width * CGFloat(i) / CGFloat(bins.count - 1)
            path.addLine(to: CGPoint(x: x, y: box.maxY - CGFloat(min(1, Double(count) / peak)) * box.height))
        }
        path.addLine(to: CGPoint(x: box.maxX, y: box.maxY))
        path.closeSubpath()
        return path
    }
}

/// The color a Split Toning side tints toward, as a dot: the hue at full
/// strength, faint while its saturation is 0.
struct SplitToneSwatch: View {
    let hue: Double
    let saturation: Double

    var body: some View {
        let c = SplitToning.swatch(hue: hue, saturation: 100)
        Circle()
            .fill(Color(.displayP3, red: c.x, green: c.y, blue: c.z))
            .frame(width: 10, height: 10)
            .overlay(Circle().strokeBorder(.primary.opacity(0.25), lineWidth: 0.5))
            .opacity(saturation == 0 ? 0.35 : 0.35 + 0.65 * min(saturation / 40, 1))
            .accessibilityHidden(true)
    }
}
