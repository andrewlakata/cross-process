import Foundation

/// White balance as the user set it.
public enum WhiteBalance: Codable, Sendable, Equatable {
    case asShot
    case custom(temperatureKelvin: Double, tint: Double)
    /// A finished image's (a JPEG's): how far its colors move, -100...100
    /// each, 0 leaving them as they are.
    case shift(temperature: Double, tint: Double)
}

/// Develop settings. Every field is optional: nil means "default", and only
/// set fields are written, which keeps sidecars small and lets a preset carry
/// just the fields it means to change.
public struct EditSettings: Codable, Sendable, Equatable {
    /// Linear gain in stops, -5...5.
    public var exposureEV: Double?
    /// -100...100.
    public var contrast: Double?
    /// -100...100 each.
    public var highlights: Double?
    public var shadows: Double?
    public var whites: Double?
    public var blacks: Double?
    /// Film grain: amount 0...100 (nil is none), size as a film ISO 20...6400.
    public var grainAmount: Double?
    public var grainSize: Double?
    public var whiteBalance: WhiteBalance?
    /// The preset `whiteBalance` came from, by name, where presets share
    /// values (daylight and flash).
    public var whiteBalancePreset: String?
    public var saturation: Double?
    public var vibrance: Double?
    public var crop: Crop?
    /// Quarter turns clockwise, 1...3, on top of the camera's orientation;
    /// nil for none. The crop is on the photo as turned.
    public var rotation: Int?
    /// Rebuild clipped highlights; nil means on.
    public var highlightRecovery: Bool?
    /// A creative look, found on this Mac by its folder; `.none` means none,
    /// and nil whatever new photos start with.
    public var look: LookReference?
    /// 0...2; nil means 1.
    public var lookAmount: Double?
    /// Selective color; nil means none.
    public var colorMixer: ColorMixerSettings?
    /// The tone curve; nil means straight.
    public var toneCurve: ToneCurveSettings?
    /// Black and white; nil means colour.
    public var blackAndWhite: Bool?
    /// Split toning; nil means none.
    public var splitToning: SplitToningSettings?
    /// Sharpening; nil means none.
    public var sharpening: SharpeningSettings?
    /// Noise reduction; nil means the standard: colour 25, luminance 0
    /// (`NoiseReductionSettings.standard`), as Lightroom starts a raw.
    public var noiseReduction: NoiseReductionSettings?
    /// Lens corrections; nil means none.
    public var lensCorrection: LensCorrectionSettings?

    public init(
        exposureEV: Double? = nil, contrast: Double? = nil,
        highlights: Double? = nil, shadows: Double? = nil,
        whites: Double? = nil, blacks: Double? = nil,
        grainAmount: Double? = nil, grainSize: Double? = nil,
        whiteBalance: WhiteBalance? = nil,
        saturation: Double? = nil, vibrance: Double? = nil,
        crop: Crop? = nil,
        highlightRecovery: Bool? = nil, look: LookReference? = nil, lookAmount: Double? = nil,
        whiteBalancePreset: String? = nil
    ) {
        self.exposureEV = exposureEV
        self.contrast = contrast
        self.highlights = highlights
        self.shadows = shadows
        self.whites = whites
        self.blacks = blacks
        self.grainAmount = grainAmount
        self.grainSize = grainSize
        self.whiteBalance = whiteBalance
        self.saturation = saturation
        self.vibrance = vibrance
        self.crop = crop
        self.highlightRecovery = highlightRecovery
        self.look = look
        self.lookAmount = lookAmount
        self.whiteBalancePreset = whiteBalancePreset
    }

    /// Applies another set of settings on top: fields set in `other` win.
    public func merging(_ other: EditSettings) -> EditSettings {
        var merged = EditSettings(
            exposureEV: other.exposureEV ?? exposureEV,
            contrast: other.contrast ?? contrast,
            highlights: other.highlights ?? highlights,
            shadows: other.shadows ?? shadows,
            whites: other.whites ?? whites,
            blacks: other.blacks ?? blacks,
            grainAmount: other.grainAmount ?? grainAmount,
            grainSize: other.grainSize ?? grainSize,
            whiteBalance: other.whiteBalance ?? whiteBalance,
            saturation: other.saturation ?? saturation,
            vibrance: other.vibrance ?? vibrance,
            crop: other.crop ?? crop,
            highlightRecovery: other.highlightRecovery ?? highlightRecovery,
            look: other.look ?? look,
            lookAmount: other.lookAmount ?? lookAmount,
            whiteBalancePreset: other.whiteBalance != nil ? other.whiteBalancePreset : whiteBalancePreset
        )
        merged.colorMixer = other.colorMixer ?? colorMixer
        merged.toneCurve = other.toneCurve ?? toneCurve
        merged.blackAndWhite = other.blackAndWhite ?? blackAndWhite
        merged.splitToning = other.splitToning ?? splitToning
        merged.sharpening = other.sharpening ?? sharpening
        merged.noiseReduction = other.noiseReduction ?? noiseReduction
        merged.lensCorrection = other.lensCorrection ?? lensCorrection
        merged.rotation = other.rotation ?? rotation
        return merged
    }
}

/// Split toning: hues in degrees on the colour wheel (0 red, 120 green, 240
/// blue), saturations 0...100, balance -100 (shadows) ... 100 (highlights).
/// The same numbers as Lightroom's Split Toning.
public struct SplitToningSettings: Codable, Sendable, Equatable {
    public var highlightHue: Double
    public var highlightSaturation: Double
    public var shadowHue: Double
    public var shadowSaturation: Double
    public var balance: Double

    public init(highlightHue: Double, highlightSaturation: Double, shadowHue: Double, shadowSaturation: Double,
                balance: Double) {
        self.highlightHue = highlightHue
        self.highlightSaturation = highlightSaturation
        self.shadowHue = shadowHue
        self.shadowSaturation = shadowSaturation
        self.balance = balance
    }
}

/// Sharpening: amount 0...150 and radius 0.5...3 pixels, as Lightroom's.
public struct SharpeningSettings: Codable, Sendable, Equatable {
    public var amount: Double
    public var radius: Double

    public init(amount: Double, radius: Double) {
        self.amount = amount
        self.radius = radius
    }
}

/// Noise reduction: luminance (fine grain) and colour (blotches), each
/// 0...100 as in Lightroom.
public struct NoiseReductionSettings: Codable, Sendable, Equatable {
    public var luminance: Double
    public var color: Double

    public init(luminance: Double, color: Double) {
        self.luminance = luminance
        self.color = color
    }

    /// What a raw starts with, and what a sidecar without noise reduction
    /// means: Lightroom's own default for raws, colour 25.
    public static let standard = NoiseReductionSettings(luminance: 0, color: 25)
}

/// Lens corrections: the lens's distortion and colour fringing, and its
/// vignetting (0...100 of it), from what the raw and Lensfun know of the lens.
public struct LensCorrectionSettings: Codable, Sendable, Equatable {
    public var profile: Bool
    public var vignette: Bool
    public var vignetteAmount: Double

    public init(profile: Bool, vignette: Bool, vignetteAmount: Double) {
        self.profile = profile
        self.vignette = vignette
        self.vignetteAmount = vignetteAmount
    }
}

/// Selective color: -100...100 for each of eight bands of hue, in the order
/// red, orange, yellow, green, aqua, blue, purple, magenta.
public struct ColorMixerSettings: Codable, Sendable, Equatable {
    public var hue: [Double]
    public var saturation: [Double]
    public var luminance: [Double]

    public init(hue: [Double], saturation: [Double], luminance: [Double]) {
        self.hue = hue
        self.saturation = saturation
        self.luminance = luminance
    }
}

/// A tone curve: points [input, output], 0...1, on display-encoded values.
/// A channel that is nil is straight.
public struct ToneCurveSettings: Codable, Sendable, Equatable {
    public var master: [[Double]]?
    public var red: [[Double]]?
    public var green: [[Double]]?
    public var blue: [[Double]]?

    public init(master: [[Double]]? = nil, red: [[Double]]? = nil, green: [[Double]]? = nil,
                blue: [[Double]]? = nil) {
        self.master = master
        self.red = red
        self.green = green
        self.blue = blue
    }
}

/// A look by name, and the folder it was loaded from. Looks are never copied
/// into sidecars: a converted commercial profile stays where the user keeps it.
public struct LookReference: Codable, Sendable, Equatable, Hashable {
    public var name: String
    public var path: String

    public init(name: String, path: String) {
        self.name = name
        self.path = path
    }

    /// No look, chosen for a photo that would otherwise start with one
    /// (a raw, while new raws start with Standard). A sidecar with no look
    /// at all follows whatever new photos start with.
    public static let none = LookReference(name: "None", path: "cross-process:none")

    public var isNone: Bool { path == Self.none.path }
}

/// Crop and straighten, on the upright photo. `x`, `y`, `width` and
/// `height` are fractions of the photo's width and height; the rectangle
/// turns about its center by `angleDegrees` (positive turns the photo
/// clockwise under it). `aspect` and `portrait` are the ratio chosen for it.
public struct Crop: Codable, Sendable, Equatable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double
    public var angleDegrees: Double
    /// "original", "4x3", "4x5", "16x9" or "xpan".
    public var aspect: String?
    /// The ratio's vertical form; nil follows the photo.
    public var portrait: Bool?

    public init(x: Double, y: Double, width: Double, height: Double, angleDegrees: Double = 0,
                aspect: String? = nil, portrait: Bool? = nil) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.angleDegrees = angleDegrees
        self.aspect = aspect
        self.portrait = portrait
    }
}

/// The edit sidecar written next to each raw: `<raw file name>.edit.json`.
public struct EditDocument: Codable, Sendable, Equatable {
    public static let currentFormat = "cross-process.edit/1"

    public var format: String
    /// The color pipeline version these settings were made with. Old edits
    /// keep rendering with their own version until the user upgrades them.
    public var pipelineVersion: Int
    public var settings: EditSettings
    /// Named versions of the settings.
    public var snapshots: [String: EditSettings]?
    /// Virtual copies' settings, by copy number ("1", "2"…): more versions
    /// of the photo, each shown as a photo of its own.
    public var copies: [String: EditSettings]?

    public init(pipelineVersion: Int, settings: EditSettings = EditSettings(),
                snapshots: [String: EditSettings]? = nil, copies: [String: EditSettings]? = nil) {
        self.format = Self.currentFormat
        self.pipelineVersion = pipelineVersion
        self.settings = settings
        self.snapshots = snapshots
        self.copies = copies
    }
}
