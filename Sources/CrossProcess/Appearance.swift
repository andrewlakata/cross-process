import AppKit
import ColorPipeline
import Lenses
import SwiftUI

/// What raw photos show before they are given a look: the built-in
/// Standard (close to the camera's own picture), or none (the neutral base
/// rendering). JPEGs always start with none.
enum RawStartLook: String, CaseIterable, Identifiable {
    case standard, none

    static let key = "rawStartLook"

    var id: Self { self }

    var title: String {
        switch self {
        case .standard: "Standard"
        case .none: "None"
        }
    }

    var look: Look? { self == .standard ? .standard : nil }

    static var saved: RawStartLook {
        UserDefaults.standard.string(forKey: key).flatMap(RawStartLook.init) ?? .standard
    }
}

/// The lens corrections raw photos start with: a main switch, and under
/// it distortion (with colour fringing, on by default) and vignetting (off
/// by default: taken out in full, the corners can look too bright).
enum RawStartLens {
    static let key = "rawLensCorrections"
    static let distortionKey = "rawLensDistortion"
    static let vignettingKey = "rawLensVignetting"
    static let defaults = (enabled: true, distortion: true, vignetting: false)

    static func options(enabled: Bool, distortion: Bool, vignetting: Bool) -> LensCorrectionOptions {
        LensCorrectionOptions(profile: enabled && distortion, vignette: enabled && vignetting)
    }

    static var saved: LensCorrectionOptions {
        let d = UserDefaults.standard
        func bool(_ key: String, _ fallback: Bool) -> Bool { d.object(forKey: key) as? Bool ?? fallback }
        return options(enabled: bool(key, defaults.enabled), distortion: bool(distortionKey, defaults.distortion),
                       vignetting: bool(vignettingKey, defaults.vignetting))
    }
}

/// The whole app is dark, whatever the Mac is set to, so the interface
/// stays out of the way of the photo. Set on NSApp, so windows, sheets,
/// menus and panels all match.
enum AppAppearance {
    @MainActor static func apply() {
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
    }
}

/// The interface in grays, so no color competes with the photo's. AppKit and
/// SwiftUI draw their controls, selections and sidebar icons in the accent
/// color: asking for the graphite accent makes them gray. It is a default
/// for this app only, never written to disk; an accent chosen in System
/// Settings still wins. Our own controls use the grays below.
enum Monochrome {
    static func register() {
        UserDefaults.standard.register(defaults: [
            "AppleAccentColor": -1,
            "AppleHighlightColor": "0.847059 0.847059 0.862745 Graphite",
        ])
    }

    /// Behind a toggle or preset that is on.
    static let selectedFill = Color.primary.opacity(0.16)
    /// Around the selected thumbnail.
    static let selectedBorder = Color.primary.opacity(0.85)
    /// Around thumbnails selected along with it.
    static let alsoSelectedBorder = Color.primary.opacity(0.4)
}

/// Neutral grays behind photos. Kept neutral so the surround does not
/// tint how a photo's color reads.
enum Surface {
    /// Behind the preview and the grids.
    static let canvas = Shade(0.12)
    static let filmstrip = Shade(0.09)
    /// Where a thumbnail sits while it loads.
    static let well = Shade(0.16)

    struct Shade {
        let white: CGFloat

        init(_ white: CGFloat) { self.white = white }

        /// sRGB gray, as SwiftUI's Color(white:) is.
        var color: Color { Color(.sRGB, white: white, opacity: 1) }

        /// The same gray in linear light, for the Metal preview.
        var linear: Float {
            let w = Double(white)
            return Float(w <= 0.04045 ? w / 12.92 : pow((w + 0.055) / 1.055, 2.4))
        }
    }
}
