import Foundation
import simd

/// Two film looks that ship with the app, made here from a handful of
/// settings, by eye, on the same machinery as Standard: our own reading of
/// a colour negative and a black and white 35mm film as a lab scans them,
/// not a copy of any film's or anyone's profile.
extension Look {
    /// Warm, punchy colour negative: a gentle S-curve with a soft
    /// shoulder, rich reds, oranges and yellows, vivid greens kept cool, not
    /// yellow, deep royal-blue skies, and a warm cast that grows toward
    /// the highlights.
    public static let colorFilmSettings = StandardSettings(
        lightness: [SIMD2(0, 0), SIMD2(0.1, 0.065), SIMD2(0.25, 0.215), SIMD2(0.5, 0.515),
                    SIMD2(0.75, 0.79), SIMD2(0.9, 0.922), SIMD2(1, 0.985)],
        //        red   orange yellow green  cyan   sky    blue   purple
        hues: [25, 55, 95, 135, 185, 230, 265, 320],
        chromaByHue: [1.36, 1.3, 1.3, 1.2, 1.1, 1.3, 1.3, 1.15],
        hueShift: [3, 2, -4, 1, 4, 5, 3, 0],
        lightnessByChroma: [0.02, 0.04, 0.06, 0, 0, -0.02, -0.04, 0],
        chroma: 1.4,
        chromaFadeFrom: 0.82,
        shadowTint: SIMD2(0.001, 0.005),
        highlightTint: SIMD2(0.003, 0.011))

    /// Contrasty 35mm black and white, pushed a little: deep blacks, bright
    /// highlights, a steep middle. Its grey takes more from blue and less
    /// from green than the eye does, as panchromatic film sees, so skies
    /// print lighter and foliage a touch darker.
    public static let bwFilmSettings = StandardSettings(
        lightness: [SIMD2(0, 0), SIMD2(0.12, 0.075), SIMD2(0.3, 0.28), SIMD2(0.5, 0.57),
                    SIMD2(0.7, 0.81), SIMD2(0.88, 0.955), SIMD2(1, 1)],
        hues: [0, 180], chromaByHue: [1, 1], hueShift: [0, 0], lightnessByChroma: [0, 0],
        chromaFadeFrom: 1,
        greyMix: SIMD3(0.2, 0.44, 0.36))

    public static let colorFilm = makeStandard(colorFilmSettings, name: "Color Film")
    public static let bwFilm = makeStandard(bwFilmSettings, name: "B&W Film")

    /// Every look the app makes itself, in menu order.
    public static let builtIns: [Look] = [standard, colorFilm, bwFilm]

    /// Earlier names of built-in looks, so edits that name them still find them.
    static let renamedBuiltIns = ["Film Color Negative": "Color Film", "Film Contrasty B&W": "B&W Film"]

    /// The built-in look named by `path`, if it is one.
    public static func builtIn(atPath path: String) -> Look? {
        guard path.hasPrefix(builtInRoot) else { return nil }
        let given = URL(fileURLWithPath: path).standardizedFileURL
        let name = renamedBuiltIns[given.lastPathComponent] ?? given.lastPathComponent
        return builtIns.first { $0.name == name }
    }
}
