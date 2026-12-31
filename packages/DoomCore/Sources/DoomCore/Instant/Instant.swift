import Foundation

/// An answer worked out on the phone while the question is still being typed.
public struct Instant: Sendable, Hashable, Codable {
    /// What the particles should draw.
    public var scene: Scene
    /// The big line, such as "9,712 km". Empty when the drawing says it all.
    public var headline: String
    /// The small line under it.
    public var detail: String
    /// True when every word was understood, so pressing Return can keep this answer without asking a model.
    public var isComplete: Bool

    public init(scene: Scene, headline: String = "", detail: String = "", isComplete: Bool) {
        self.scene = scene
        self.headline = headline
        self.detail = detail
        self.isComplete = isComplete
    }

    public enum Scene: Sendable, Hashable, Codable {
        case globe(from: Place?, to: Place?)
        /// `frozenAt` is nil while the clock should tick and set once the answer is kept.
        case clock(zone: String, isNight: Bool, frozenAt: Date?)
        case split(shares: Int, tip: Double)
        case surface(expression: String)
        case emoji(String)
        case color(RGB, sunset: Double?)
        case number(String)
        case days(Int)
    }

    /// The same answer with anything that moves stopped at `date`, so history stays true.
    public func kept(at date: Date) -> Instant {
        guard case .clock(let zone, let isNight, nil) = scene else { return self }
        var copy = self
        copy.scene = .clock(zone: zone, isNight: isNight, frozenAt: date)
        return copy
    }

    /// The answer as plain text, for copying and for telling an agent what is already on screen.
    public var plainText: String {
        [headline, detail].filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

/// An instant answer together with the parts of the text that led to it.
public struct Reading: Sendable, Equatable {
    public var instant: Instant
    /// UTF-16 ranges the engine understood, ready for `NSAttributedString`.
    public var understood: [Range<Int>]
}

public struct RGB: Sendable, Hashable, Codable {
    public var red: Double
    public var green: Double
    public var blue: Double

    public init(red: Double, green: Double, blue: Double) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    public init(hex: UInt32) {
        self.init(red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }

    public var hexString: String {
        func byte(_ value: Double) -> Int { Int((min(max(value, 0), 1) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", byte(red), byte(green), byte(blue))
    }

    /// WCAG relative luminance.
    public var luminance: Double {
        func linear(_ value: Double) -> Double {
            value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    /// True when black text reads better than white on this colour.
    public var prefersDarkText: Bool {
        (luminance + 0.05) / 0.05 > 1.05 / (luminance + 0.05)
    }
}
