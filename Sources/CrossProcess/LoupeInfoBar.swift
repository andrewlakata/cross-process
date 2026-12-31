import RawDecode
import SwiftUI

/// A slim bar under the loupe's photo: its rating and flag, then how it was
/// taken, each with a small icon. One line when the window is wide enough,
/// two when it is not.
struct LoupeInfoBar: View {
    let model: DevelopModel

    var body: some View {
        FlowLayout(spacing: 14, lineSpacing: 4) {
            if let rating = model.selectedRating {
                HStack(spacing: 8) {
                    StarRating(stars: rating.stars, size: 10) { model.setStars($0) }
                    FlagButtons(flag: rating.flag) { flag in model.setFlag(rating.flag == flag ? .none : flag) }
                        .font(.system(size: 10))
                }
            }
            // Always all six, in this order, each as wide as its text, evenly
            // spaced.
            let m = model.metadata
            let camera = m.map { "\($0.make) \($0.model)".trimmingCharacters(in: .whitespaces) } ?? ""
            Detail(icon: "camera", text: camera, help: "Camera")
            Detail(icon: "circle.circle", text: m?.lens ?? "", help: "Lens")
            Detail(icon: "viewfinder", text: m.flatMap { $0.focalLengthMillimeters > 0
                       ? String(format: "%.0f mm", $0.focalLengthMillimeters) : nil } ?? "",
                   help: "Focal length")
            Detail(icon: "camera.aperture", text: m.flatMap { $0.aperture > 0
                       ? String(format: "f/%.1f", $0.aperture) : nil } ?? "",
                   help: "Aperture")
            Detail(icon: "timer", text: m.flatMap { $0.shutterSeconds > 0 ? PhotoInfo.shutter($0.shutterSeconds) : nil } ?? "",
                   help: "Shutter speed")
            Detail(icon: "circle.lefthalf.filled", text: m.flatMap { $0.iso > 0
                       ? String(format: "ISO %.0f", $0.iso) : nil } ?? "",
                   help: "ISO")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
        .background(Surface.filmstrip.color)
    }

    private struct Detail: View {
        let icon: String
        /// Empty shows a dash: the slot stays where it is.
        let text: String
        let help: String
        /// The text's slot, in points; nil to fit the text. Text longer than
        /// its slot (or than 260 points) is cut short in the middle.
        var width: CGFloat?

        var body: some View {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
                Text(text.isEmpty ? "\u{2014}" : text)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(text.isEmpty ? .tertiary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(width: width, alignment: .leading)
                    .frame(maxWidth: width ?? 260, alignment: .leading)
                    .fixedSize(horizontal: width == nil, vertical: false)
            }
            .help(text.isEmpty ? "\(help): not recorded" : "\(help): \(text)")
        }
    }
}

/// Lays its views out left to right, starting a new line when one would
/// not fit.
struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let lines = arrange(subviews, width: proposal.width ?? .infinity)
        let width = lines.map(\.width).max() ?? 0
        let height = lines.map(\.height).reduce(0, +) + lineSpacing * CGFloat(max(0, lines.count - 1))
        return CGSize(width: proposal.width ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for line in arrange(subviews, width: bounds.width) {
            var x = bounds.minX
            for (index, size) in line.items {
                subviews[index].place(at: CGPoint(x: x, y: y + (line.height - size.height) / 2),
                                      proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += line.height + lineSpacing
        }
    }

    private struct Line {
        var items: [(Int, CGSize)] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> [Line] {
        var lines: [Line] = []
        var line = Line()
        for (index, subview) in subviews.enumerated() {
            let size = subview.sizeThatFits(.unspecified)
            let needed = line.items.isEmpty ? size.width : line.width + spacing + size.width
            if needed > width, !line.items.isEmpty {
                lines.append(line)
                line = Line()
            }
            line.width = line.items.isEmpty ? size.width : line.width + spacing + size.width
            line.height = max(line.height, size.height)
            line.items.append((index, size))
        }
        if !line.items.isEmpty { lines.append(line) }
        return lines
    }
}
