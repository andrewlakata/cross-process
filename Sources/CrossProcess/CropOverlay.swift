import SwiftUI

/// The crop frame drawn over the loupe while the crop tool is open: the
/// photo outside the crop is dimmed, with thirds and corner grips inside.
/// Drawing only: the loupe's own view takes the presses and drags
/// (DevelopModel.cropMouse), so they reach it over the Metal view.
struct CropOverlay: View {
    let model: DevelopModel

    var body: some View {
        GeometryReader { geometry in
            if let rect = model.cropRectInView {
                ZStack {
                    Path { p in
                        p.addRect(CGRect(origin: .zero, size: geometry.size))
                        p.addRect(rect)
                    }
                    .fill(.black.opacity(0.55), style: FillStyle(eoFill: true))
                    Path { p in
                        for i in 1...2 {
                            let x = rect.minX + rect.width * CGFloat(i) / 3
                            let y = rect.minY + rect.height * CGFloat(i) / 3
                            p.move(to: CGPoint(x: x, y: rect.minY)); p.addLine(to: CGPoint(x: x, y: rect.maxY))
                            p.move(to: CGPoint(x: rect.minX, y: y)); p.addLine(to: CGPoint(x: rect.maxX, y: y))
                        }
                    }
                    .stroke(.white.opacity(0.45), lineWidth: 0.5)
                    Path { $0.addRect(rect) }.stroke(.white.opacity(0.9), lineWidth: 1)
                    Path { p in
                        let arm = min(16, rect.width / 3, rect.height / 3)
                        for (c, dx, dy) in [(CGPoint(x: rect.minX, y: rect.minY), 1.0, 1.0),
                                            (CGPoint(x: rect.maxX, y: rect.minY), -1, 1),
                                            (CGPoint(x: rect.maxX, y: rect.maxY), -1, -1),
                                            (CGPoint(x: rect.minX, y: rect.maxY), 1, -1)] {
                            p.move(to: CGPoint(x: c.x + arm * dx, y: c.y)); p.addLine(to: c)
                            p.addLine(to: CGPoint(x: c.x, y: c.y + arm * dy))
                        }
                    }
                    .stroke(.white, style: StrokeStyle(lineWidth: 3, lineCap: .square))
                }
            }
        }
        .allowsHitTesting(false)
    }
}
