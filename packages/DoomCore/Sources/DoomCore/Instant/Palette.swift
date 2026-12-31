import Foundation

/// Reads colours out of words: "teal", "#ff6430", "sunset orange, but darker".
enum Palette {
    private static let names: [String: UInt32] = [
        "red": 0xE5342B, "orange": 0xFF8A1F, "yellow": 0xFFD21F, "green": 0x2FA84F, "blue": 0x2563EB, "purple": 0x7C3AED,
        "pink": 0xFF6FA5, "brown": 0x7A4A2B, "black": 0x0B0B0C, "white": 0xFFFFFF, "grey": 0x8A8A8E, "gray": 0x8A8A8E,
        "teal": 0x0D9488, "cyan": 0x22C5E0, "magenta": 0xE0218A, "indigo": 0x4338CA, "violet": 0x8B5CF6, "lime": 0xA3E635,
        "mint": 0x98E4C1, "navy": 0x0B1F4B, "maroon": 0x6B1022, "olive": 0x6B7021, "beige": 0xEADFC8, "cream": 0xFFF6DF,
        "coral": 0xFF6F59, "salmon": 0xFA8072, "peach": 0xFFC7A1, "gold": 0xE0A526, "silver": 0xC2C5CA, "lavender": 0xC4B5FD,
        "turquoise": 0x2DD4BF, "crimson": 0xC2132F, "scarlet": 0xE8260F, "burgundy": 0x5C0F22, "rust": 0xA8431A,
        "charcoal": 0x2B2D31, "ivory": 0xFBF7EA, "khaki": 0xB6A878, "amber": 0xFFB000, "emerald": 0x059669, "ruby": 0xB0122E,
        "sapphire": 0x1744B8, "plum": 0x6E2A62, "mustard": 0xD9A514, "terracotta": 0xC65D3B, "fuchsia": 0xD61FD0,
        "sunset orange": 0xFF6430, "sunset": 0xFF6430, "sunset pink": 0xFF6E7F, "sunset red": 0xE8412B, "sunset purple": 0x8A3F7D,
        "sky blue": 0x7CC6FE, "royal blue": 0x2A52E0, "baby blue": 0xA9D6F5, "midnight blue": 0x10184A, "electric blue": 0x1F5BFF,
        "forest green": 0x1F5B36, "sage green": 0x9CAF88, "sage": 0x9CAF88, "olive green": 0x6B7021, "neon green": 0x39FF14,
        "racing green": 0x0F4A32, "hot pink": 0xFF3D9A, "rose gold": 0xD9A08F, "blood orange": 0xE2401B, "burnt orange": 0xC2521A,
        "brick red": 0x9E3324, "off white": 0xF7F5EF, "lemon yellow": 0xFFF04D,
    ]

    private static let sunsets: Set<String> = ["sunset", "sunset orange", "sunset pink", "sunset red", "sunset purple"]
    private static let fillers: Set<String> = [",", "but", "a", "bit", "little", "and", "make", "it", "the", "slightly", "colour", "color", "in", "please"]

    static func read(_ reader: Reader, in source: String) -> Reading? {
        var reader = reader
        guard let (base, name) = takeColor(&reader, in: source) else { return nil }
        var color = base
        // How far the sun has gone down: "darker" sets it, "lighter" lifts it.
        var depth = 0.0
        while let token = reader.current {
            let much = token.text == "much" || token.text == "way"
            if much { reader.skip() }
            guard let next = reader.current else { break }
            let amount = much ? 1.8 : 1.0
            switch next.text {
            case "darker", "deeper", "dimmer": color = scaled(color, lightness: pow(0.64, amount)); depth += amount; reader.take()
            case "lighter", "brighter", "paler": color = lifted(color, by: 0.32 * amount); depth -= amount; reader.take()
            case "warmer": color = shifted(color, red: 0.07 * amount, blue: -0.07 * amount); reader.take()
            case "cooler", "colder": color = shifted(color, red: -0.07 * amount, blue: 0.07 * amount); reader.take()
            case "muted", "softer", "duller", "desaturated": color = saturated(color, by: 1 - 0.4 * min(amount, 2)); reader.take()
            case "bolder", "stronger", "saturated", "vivid": color = saturated(color, by: 1 + 0.35 * amount); reader.take()
            case let word where fillers.contains(word): reader.skip()
            default:
                guard reader.isTypingLastWord(in: source) else { return nil }
                return reading(color, name: name, depth: depth, reader: reader, isComplete: false)
            }
        }
        return reading(color, name: name, depth: depth, reader: reader, isComplete: true)
    }

    private static func reading(_ color: RGB, name: String?, depth: Double, reader: Reader, isComplete: Bool) -> Reading {
        let sunset = name.map(sunsets.contains) == true ? min(max(0.12 + depth * 0.38, 0), 0.85) : nil
        return Reading(
            instant: Instant(scene: .color(color, sunset: sunset), headline: color.hexString, isComplete: isComplete),
            understood: reader.understood
        )
    }

    private static func takeColor(_ reader: inout Reader, in source: String) -> (RGB, String?)? {
        guard let token = reader.current else { return nil }
        if token.text == "#" {
            // The lexer splits "#ff6430" into pieces, so read the digits back from the text.
            let start = token.range.upperBound
            let digits = String(source.utf16.dropFirst(start).prefix { UInt8(exactly: $0).map { isxdigit(Int32($0)) != 0 } ?? false }) ?? ""
            let long = digits.count == 3 ? digits.map { "\($0)\($0)" }.joined() : digits
            guard long.count == 6, let value = UInt32(long, radix: 16) else { return nil }
            let count = reader.remaining.prefix { $0.range.lowerBound < start + digits.count }.count
            reader.take(count)
            return (RGB(hex: value), nil)
        }
        for count in [2, 1] {
            let words = reader.remaining.prefix(count)
            guard words.count == count else { continue }
            let name = words.map(\.text).joined(separator: " ")
            if let value = names[name] {
                reader.take(count)
                return (RGB(hex: value), name)
            }
        }
        return nil
    }

    private static func scaled(_ color: RGB, lightness: Double) -> RGB {
        // Shadows of a colour lose their weakest channels first, which keeps "darker orange" from turning grey-brown.
        let peak = max(color.red, color.green, color.blue, 0.0001)
        func dim(_ value: Double) -> Double { value * lightness * pow(value / peak, 0.35) * 1.19 }
        return RGB(red: min(1, dim(color.red)), green: dim(color.green), blue: dim(color.blue))
    }

    private static func lifted(_ color: RGB, by amount: Double) -> RGB {
        let share = min(amount, 0.9)
        func lift(_ value: Double) -> Double { value + (1 - value) * share }
        return RGB(red: lift(color.red), green: lift(color.green), blue: lift(color.blue))
    }

    private static func shifted(_ color: RGB, red: Double, blue: Double) -> RGB {
        RGB(red: min(max(color.red + red, 0), 1), green: color.green, blue: min(max(color.blue + blue, 0), 1))
    }

    private static func saturated(_ color: RGB, by factor: Double) -> RGB {
        let grey = 0.3 * color.red + 0.59 * color.green + 0.11 * color.blue
        func mix(_ value: Double) -> Double { min(max(grey + (value - grey) * factor, 0), 1) }
        return RGB(red: mix(color.red), green: mix(color.green), blue: mix(color.blue))
    }
}
