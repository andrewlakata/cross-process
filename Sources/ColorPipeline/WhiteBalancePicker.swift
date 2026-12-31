import RawDecode
import simd

extension RawSensorData {
    /// Mean camera RGB in a region, before any white balance, for the white
    /// balance picker. The region is in sensor coordinates (before rotation),
    /// as fractions of the frame. Saturated photosites are skipped, since a
    /// clipped channel no longer tells the light's color.
    public func averageCameraRGB(x: Double, y: Double, width: Double, height: Double) -> SIMD3<Double>? {
        let x0 = max(0, Int(x * Double(self.width))), y0 = max(0, Int(y * Double(self.height)))
        let x1 = min(self.width, Int((x + width) * Double(self.width)))
        let y1 = min(self.height, Int((y + height) * Double(self.height)))
        guard x1 > x0 + 1, y1 > y0 + 1 else { return nil }

        var sum = SIMD3<Double>(repeating: 0)
        var count = SIMD3<Double>(repeating: 0)
        for row in y0..<y1 {
            for col in x0..<x1 {
                let pos = patternIndex(x: col, y: row)
                let value = Double(photosites[row * self.width + col])
                let black = Double(blackLevels[pos])
                let range = Double(whiteLevel) - black
                guard range > 0, value < black + 0.98 * range else { continue }
                let channel = Int(cfa[pos].rawValue)
                sum[channel] += max(0, value - black) / range
                count[channel] += 1
            }
        }
        guard count.min() > 0 else { return nil }
        return sum / count
    }
}
