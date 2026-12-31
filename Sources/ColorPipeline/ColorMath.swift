import simd

/// Color science constants and the CPU side of the pipeline's math. The Metal
/// kernels run the same formulas; tests compare the two.
public enum ColorMath {
    /// Linear Rec. 2020 (D65) to CIE XYZ. The working space.
    public static let rec2020ToXYZ = simd_double3x3(rows: [
        SIMD3(0.636958048301291, 0.144616903586208, 0.168880975164172),
        SIMD3(0.262700212011267, 0.677998071518871, 0.059301716469862),
        SIMD3(0.000000000000000, 0.028072693049087, 1.060985057710791),
    ])

    /// Linear Display P3 (D65) to CIE XYZ. The output space.
    public static let displayP3ToXYZ = simd_double3x3(rows: [
        SIMD3(0.486570948648216, 0.265667693169093, 0.198217285234362),
        SIMD3(0.228974564069749, 0.691738521836506, 0.079286914093745),
        SIMD3(0.000000000000000, 0.045113381858903, 1.043944368900976),
    ])

    public static let rec2020ToDisplayP3 = displayP3ToXYZ.inverse * rec2020ToXYZ

    /// Camera RGB (white balanced) to linear Rec. 2020, from the camera's
    /// XYZ-to-camera matrix. Rows are normalized first so that camera white
    /// (1, 1, 1) after white balance maps to working-space white, the same
    /// approach dcraw and LibRaw use. Without a matrix, returns identity.
    public static func cameraToWorking(xyzToCamera: [Float]?) -> simd_double3x3 {
        guard let m = xyzToCamera, m.count == 9 else { return matrix_identity_double3x3 }
        let xyzToCam = simd_double3x3(rows: [
            SIMD3(Double(m[0]), Double(m[1]), Double(m[2])),
            SIMD3(Double(m[3]), Double(m[4]), Double(m[5])),
            SIMD3(Double(m[6]), Double(m[7]), Double(m[8])),
        ])
        let workingToCam = xyzToCam * rec2020ToXYZ
        let t = workingToCam.transpose
        var rows = [t.columns.0, t.columns.1, t.columns.2]
        for i in rows.indices {
            let sum = rows[i].sum()
            if sum != 0 { rows[i] /= sum }
        }
        return simd_double3x3(rows: rows).inverse
    }

    /// As-shot multipliers scaled so the smallest is 1. Sensor clipping then
    /// lands at 1.0 in every channel, which keeps clipped highlights neutral.
    public static func normalizedWhiteBalance(_ wb: [Float]) -> SIMD3<Float> {
        guard wb.count == 3, wb.allSatisfy({ $0 > 0 }) else { return SIMD3(1, 1, 1) }
        let v = SIMD3(wb[0], wb[1], wb[2])
        return v / v.min()
    }

    /// Exposure slider (stops) to linear gain.
    public static func gain(exposureEV: Float) -> Float { powf(2, exposureEV) }

    /// Contrast slider (-100...100) to the display transform's slope at
    /// middle grey (log display against log scene): each 100 doubles it.
    public static func toneContrast(_ slider: Float) -> Float {
        1.35 * powf(2, max(-100, min(100, slider)) / 100)
    }
}

public enum TransferFunction {
    /// The sRGB / Display P3 encoding curve.
    public static func encodeSRGB(_ x: Float) -> Float {
        let v = max(0, min(1, x))
        return v <= 0.0031308 ? 12.92 * v : 1.055 * powf(v, 1 / 2.4) - 0.055
    }

    /// Its inverse: encoded 0...1 to linear.
    public static func decodeSRGB(_ x: Float) -> Float {
        let v = max(0, min(1, x))
        return v <= 0.04045 ? v / 12.92 : powf((v + 0.055) / 1.055, 2.4)
    }
}
