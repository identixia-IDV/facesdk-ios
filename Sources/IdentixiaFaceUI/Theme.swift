import SwiftUI

/// The Identixia palette.
///
/// The same values as the Android design system, to the hex digit. Two platforms whose
/// brand blue differs by a shade look like two products, and nobody ever notices in time
/// because nobody sees them side by side.
public enum Brand {

    public static let blue = Color(hex: 0x2456EE)
    public static let blueDeep = Color(hex: 0x1744D0)
    public static let blueSoft = Color(hex: 0xE7EDFF)
    public static let blueGlow = Color(hex: 0xE9ECFA)

    public static let ink = Color(hex: 0x172320)
    public static let inkSoft = Color(hex: 0x23313D)
    public static let muted = Color(hex: 0x68716D)

    public static let paper = Color(hex: 0xFAFAF7)
    public static let paperWarm = Color(hex: 0xFFFDF6)
    public static let line = Color(hex: 0xDFE3DC)

    public static let lime = Color(hex: 0xCAFFB4)
    public static let limeDeep = Color(hex: 0x3B5144)
    public static let mint = Color(hex: 0xC1EFCC)

    public static let night = Color(hex: 0x101815)
    public static let nightRaised = Color(hex: 0x172320)
    public static let nightLine = Color(hex: 0x2B3A33)

    public static let amber = Color(hex: 0xB7791F)
    public static let amberSoft = Color(hex: 0xFDF3DD)
    public static let rose = Color(hex: 0xC0392B)
    public static let roseSoft = Color(hex: 0xFCE9E6)
    public static let green = Color(hex: 0x2F7D53)
    public static let greenSoft = Color(hex: 0xE2F4E8)

    /// The recording dot. Deliberately not ``rose``: this one means "running", not "wrong".
    public static let liveRed = Color(hex: 0xFF4D4F)

    /// The active-liveness target band.
    ///
    /// Its own colour on purpose. Green means passed, red means failed and the primary
    /// blue is the progress ring, so a target borrowing any of them would say something it
    /// does not mean. This sits between the brand blue and the lime, and it survives being
    /// drawn over a face in almost any light.
    public static let beacon = Color(hex: 0x3DDCFF)

    /// The dark behind a preview, so a loading or blocked camera still reads as a camera.
    public static let cameraBackdrop = Color(hex: 0x0B0F0D)
}

/// Semantic colours that follow light and dark mode.
///
/// SwiftUI has no `MaterialTheme.colorScheme`, so these are the handful of roles the
/// components actually use, resolved per scheme rather than hard-coded light.
public struct FaceTheme {

    public var scheme: ColorScheme

    public init(_ scheme: ColorScheme) { self.scheme = scheme }

    private var dark: Bool { scheme == .dark }

    public var background: Color { dark ? Brand.night : Brand.paper }
    public var surface: Color { dark ? Brand.nightRaised : .white }
    public var surfaceHigh: Color { dark ? Color(hex: 0x1E2B26) : Color(hex: 0xEDEFE9) }
    public var surfaceHighest: Color { dark ? Color(hex: 0x24322C) : Color(hex: 0xE7E9E3) }
    public var onSurface: Color { dark ? Brand.paperWarm : Brand.ink }
    public var onSurfaceVariant: Color { dark ? Color(hex: 0x9AA49E) : Brand.muted }
    public var outline: Color { dark ? Brand.nightLine : Brand.line }
    public var primary: Color { dark ? Color(hex: 0x9FB6FF) : Brand.blue }
    public var onPrimary: Color { dark ? Color(hex: 0x0A1F6B) : .white }
}

private struct FaceThemeKey: EnvironmentKey {
    static let defaultValue = FaceTheme(.light)
}

public extension EnvironmentValues {
    var faceTheme: FaceTheme {
        get { self[FaceThemeKey.self] }
        set { self[FaceThemeKey.self] = newValue }
    }
}

public extension View {
    /// Resolves the Identixia theme for the current colour scheme and puts it in the
    /// environment. Apply once, at the root of anything using these components.
    func identixiaTheme() -> some View {
        modifier(IdentixiaThemeModifier())
    }
}

private struct IdentixiaThemeModifier: ViewModifier {
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content
            .environment(\.faceTheme, FaceTheme(scheme))
            .tint(FaceTheme(scheme).primary)
    }
}

// MARK: - Verdict

/// How a result reads at a glance. The one vocabulary every component here shares.
public enum Verdict: Sendable {
    case pass
    case fail
    case caution
    case unknown

    public var accent: Color {
        switch self {
        case .pass: return Brand.green
        case .fail: return Brand.rose
        case .caution: return Brand.amber
        case .unknown: return Brand.muted
        }
    }

    public var container: Color {
        switch self {
        case .pass: return Brand.greenSoft
        case .fail: return Brand.roseSoft
        case .caution: return Brand.amberSoft
        case .unknown: return Brand.blueGlow
        }
    }

    public var symbol: String {
        switch self {
        case .pass: return "checkmark"
        case .fail: return "xmark"
        case .caution: return "exclamationmark"
        case .unknown: return "questionmark"
        }
    }
}

// MARK: - Type

public extension Font {
    /// Numbers that have to line up in a column. Scores, milliseconds, byte counts.
    static let faceNumeric = Font.system(.subheadline, design: .monospaced).weight(.medium)
    static let faceEyebrow = Font.system(.caption2, design: .default).weight(.semibold)
}

// MARK: - Colour from hex

public extension Color {
    /// `0xRRGGBB`. Not a string parser: a wrong literal should fail to compile, not at run time.
    init(hex: UInt32, opacity: Double = 1) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: opacity
        )
    }
}
