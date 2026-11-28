import Foundation

/// Colour schemes for the Visualizer bars. Hues use the keyboard's 0-255 scale (0 red, 85 green, 170 blue).
enum BarTheme: String, CaseIterable, Identifiable {
    case classic = "Classic"
    case rainbow = "Rainbow"
    case fire = "Fire"
    case ice = "Ice"
    case neon = "Neon"
    var id: String { rawValue }

    /// Colour of a lit key. `row` 0 = top, 5 = bottom; `band` 0 = leftmost column.
    func color(row: Int, band: Int) -> (hue: UInt8, sat: UInt8) {
        switch self {
        case .classic: return ([0, 16, 36, 85, 85, 85][row], 255)
        case .rainbow: return (UInt8(band * 240 / KeyLayout.bandCount), 255)
        case .fire: return ([40, 32, 24, 16, 8, 0][row], 255)
        case .ice: return ([128, 136, 144, 152, 160, 170][row], [90, 140, 190, 230, 255, 255][row])
        case .neon: return (UInt8(213 + band * 2), 255)
        }
    }

    /// Colour of keys that are not part of a bar, or nil for dark (they flash white when typed).
    var unlit: (hue: UInt8, sat: UInt8)? {
        self == .neon ? (165, 255) : nil
    }
}
