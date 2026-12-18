import CoreGraphics
import Foundation

/// An sRGB colour with straight (non-premultiplied) alpha.
///
/// Accepted literals:
///
/// - `#rgb`        shorthand, opaque
/// - `#rrggbb`     opaque
/// - `#aarrggbb`   alpha first, matching the `0xAARRGGBB` order SketchyBar uses
/// - `0xAARRGGBB`  accepted verbatim, so a config ported from sketchybarrc
///                 keeps working during migration
public struct Color: Equatable, Hashable, Sendable {
    public var red: Double
    public var green: Double
    public var blue: Double
    public var alpha: Double

    public init(red: Double, green: Double, blue: Double, alpha: Double = 1) {
        self.red = red.clamped01
        self.green = green.clamped01
        self.blue = blue.clamped01
        self.alpha = alpha.clamped01
    }

    public static let clear = Color(red: 0, green: 0, blue: 0, alpha: 0)
    public static let black = Color(red: 0, green: 0, blue: 0)
    public static let white = Color(red: 1, green: 1, blue: 1)

    // MARK: - Parsing

    public enum ParseFailure: Error, Equatable, Sendable {
        case missingPrefix
        case badLength(Int)
        case badDigits

        public var message: String {
            switch self {
            case .missingPrefix:
                "colour must start with '#' or '0x'"
            case .badLength(let n):
                "colour has \(n) hex digits; expected 3 (#rgb), 6 (#rrggbb) or 8 (#aarrggbb)"
            case .badDigits:
                "colour contains a character that is not a hex digit"
            }
        }

        public var hint: String {
            "example: #f4d35e, #ff141414, or 0xfff4d35e"
        }
    }

    public static func parse(_ text: String) -> Result<Color, ParseFailure> {
        var digits = text.trimmingCharacters(in: .whitespaces)

        if digits.hasPrefix("#") {
            digits.removeFirst()
        } else if digits.lowercased().hasPrefix("0x") {
            digits.removeFirst(2)
        } else {
            return .failure(.missingPrefix)
        }

        // ASCII only. Character.isHexDigit also accepts fullwidth digits,
        // which UInt8(_:radix:) then rejects; the nil became 0, so
        // "#\u{FF46}\u{FF46}..." parsed as opaque black.
        var nibbles: [Double] = []
        for scalar in digits.unicodeScalars {
            let v = scalar.value
            switch v {
            case 0x30 ... 0x39: nibbles.append(Double(v - 0x30))
            case 0x41 ... 0x46: nibbles.append(Double(v - 0x41 + 10))
            case 0x61 ... 0x66: nibbles.append(Double(v - 0x61 + 10))
            default: return .failure(.badDigits)
            }
        }

        func channel(_ index: Int) -> Double {
            (nibbles[index] * 16 + nibbles[index + 1]) / 255.0
        }

        switch nibbles.count {
        case 3:
            // #rgb expands each nibble: f -> ff
            return .success(Color(
                red: nibbles[0] * 17 / 255.0,
                green: nibbles[1] * 17 / 255.0,
                blue: nibbles[2] * 17 / 255.0
            ))

        case 6:
            return .success(Color(red: channel(0), green: channel(2), blue: channel(4)))

        case 8:
            return .success(Color(red: channel(2), green: channel(4), blue: channel(6), alpha: channel(0)))

        default:
            return .failure(.badLength(nibbles.count))
        }
    }

    // MARK: - Derivation

    public func withAlpha(_ alpha: Double) -> Color {
        Color(red: red, green: green, blue: blue, alpha: alpha)
    }

    /// Linear interpolation in sRGB space. Good enough for hover and
    /// active-state tinting; not colour-managed blending.
    public func blended(with other: Color, amount: Double) -> Color {
        let t = amount.clamped01
        return Color(
            red: red + (other.red - red) * t,
            green: green + (other.green - green) * t,
            blue: blue + (other.blue - blue) * t,
            alpha: alpha + (other.alpha - alpha) * t
        )
    }

    /// `#aarrggbb`, round-tripping through `parse`.
    public var hexString: String {
        func byte(_ value: Double) -> Int { Int((value * 255).rounded()) }
        return String(
            format: "#%02x%02x%02x%02x",
            byte(alpha), byte(red), byte(green), byte(blue)
        )
    }

    public var cgColor: CGColor {
        CGColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }

    public var isTransparent: Bool { alpha <= 0.001 }
}

private extension Double {
    var clamped01: Double { Swift.min(1, Swift.max(0, self)) }
}
