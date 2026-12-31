import Dispatch
import simd

/// Display P3 renders turned into sRGB for export, with the colours sRGB
/// can't hold brought inside it smoothly rather than clipped.
///
/// The gamut compression is the one ACES uses (Reference Gamut Compression):
/// each channel's distance from the pixel's largest channel is compressed
/// past a threshold, so colours well inside sRGB, neutrals and skin among
/// them, pass through unchanged, and the most saturated Display P3 colours
/// land just on sRGB's edge with their hue kept and their gradations intact.
/// ACES runs it on scene light; here the image is already display-referred,
/// so it runs on encoded values, where a lift of the smallest channel is as
/// large as it looks (in linear light a small lift shows up strongly).
public enum SRGBOutput {
    /// Linear Display P3 to linear sRGB (both D65).
    public static let displayP3ToSRGB: simd_double3x3 = {
        let sRGBToXYZ = simd_double3x3(rows: [
            SIMD3(0.4123907992659595, 0.3575843393838780, 0.1804807884018343),
            SIMD3(0.2126390058715104, 0.7151686787677559, 0.0721923153607337),
            SIMD3(0.0193308187155918, 0.1191947797946259, 0.9505321522496608),
        ])
        return sRGBToXYZ.inverse * ColorMath.displayP3ToXYZ
    }()

    /// Distances under this are left alone: a colour whose smallest channel
    /// is above 15% of its largest (encoded) is unchanged.
    static let threshold = SIMD3<Float>(repeating: 0.85)
    static let power: Float = 1.2

    /// The sRGB curve extended past 0...1 (mirrored below 0), so colours
    /// outside sRGB have encoded values too.
    static func encode(_ v: Float) -> Float {
        if v < 0 { return -TransferFunction.encodeSRGB(-v) }
        return v > 1 ? 1.055 * powf(v, 1 / 2.4) - 0.055 : TransferFunction.encodeSRGB(v)
    }

    static func encoded(linearP3 p3: SIMD3<Double>) -> SIMD3<Float> {
        let s = SIMD3<Float>(displayP3ToSRGB * p3)
        return SIMD3(encode(s.x), encode(s.y), encode(s.z))
    }

    /// Per channel, the farthest any Display P3 colour lies outside sRGB:
    /// the distance that compresses to exactly sRGB's edge.
    static let limits: SIMD3<Float> = {
        var far = SIMD3<Float>(repeating: 1.001)
        let n = 64
        // Every colour on the P3 cube's surface (inside ones lie nearer).
        for face in 0..<3 {
            for fixed in [0.0, 1.0] {
                for i in 0...n {
                    for j in 0...n {
                        var p = SIMD3<Double>(repeating: 0)
                        p[face] = fixed
                        p[(face + 1) % 3] = Double(i) / Double(n)
                        p[(face + 2) % 3] = Double(j) / Double(n)
                        let e = encoded(linearP3: p)
                        let peak = e.max()
                        guard peak > 1e-6 else { continue }
                        far = simd_max(far, (SIMD3(repeating: peak) - e) / peak)
                    }
                }
            }
        }
        return far + 0.001
    }()

    /// One distance, compressed: under the threshold as it is, the limit to 1.
    static func compress(_ distance: Float, limit: Float, threshold: Float) -> Float {
        guard distance > threshold else { return distance }
        let scale = (limit - threshold) / powf(powf((1 - threshold) / (limit - threshold), -power) - 1, 1 / power)
        let n = (distance - threshold) / scale
        return threshold + scale * n / powf(1 + powf(n, power), 1 / power)
    }

    /// A linear Display P3 colour as encoded sRGB, inside 0...1.
    public static func encodedSRGB(linearP3 p3: SIMD3<Float>) -> SIMD3<Float> {
        let s = encoded(linearP3: SIMD3<Double>(p3))
        let peak = s.max()
        guard peak > 0 else { return .zero }
        let distance = (SIMD3(repeating: peak) - s) / peak
        let compressed = SIMD3(compress(distance.x, limit: limits.x, threshold: threshold.x),
                               compress(distance.y, limit: limits.y, threshold: threshold.y),
                               compress(distance.z, limit: limits.z, threshold: threshold.z))
        return simd_clamp(SIMD3(repeating: peak) - compressed * peak, .zero, SIMD3(repeating: 1))
    }

    /// A render (16-bit, Display P3 encoded) as 16-bit sRGB encoded.
    public static func convert(_ image: RenderedImage) -> RenderedImage {
        // Display P3 uses the sRGB curve, so one table decodes it.
        let decode = (0...65535).map { TransferFunction.decodeSRGB(Float($0) / 65535) }
        let w = image.width, h = image.height
        var out = [UInt16](repeating: 0, count: w * h * 3)
        image.pixels.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                let source = src, destination = dst
                DispatchQueue.concurrentPerform(iterations: h) { y in
                    for x in 0..<w {
                        let i = (y * w + x) * 3
                        let p3 = SIMD3(decode[Int(source[i])], decode[Int(source[i + 1])], decode[Int(source[i + 2])])
                        let s = encodedSRGB(linearP3: p3)
                        destination[i] = UInt16((s.x * 65535).rounded())
                        destination[i + 1] = UInt16((s.y * 65535).rounded())
                        destination[i + 2] = UInt16((s.z * 65535).rounded())
                    }
                }
            }
        }
        return RenderedImage(width: w, height: h, pixels: out, orientation: image.orientation)
    }
}
