import DoomCore
import SwiftUI
import UIKit

/// Every colour of the app. A check refuses colours anywhere else.
enum Theme {
    static let black = RGB(hex: 0x000000), white = RGB(hex: 0xFFFFFF), chartreuse = RGB(hex: 0xB6F500)
    /// Chartreuse for whatever is small. On white it would disappear (1.3 to 1), so there it is olive (6.6 to 1).
    static let olive = RGB(hex: 0x466500), lime = RGB(hex: 0xC7FF2E)

    /// The one light. It is on what comes next, and only there: the caret of whoever is writing, or the decision that is
    /// waited for. In lists it marks what is chosen. This is the form for a whole field, with black words on it.
    static let accent = Color(chartreuse)
    static let onAccent = Color(black)
    /// The same light on something small: a caret, a mark, a word.
    static let light = Color(light: olive, dark: lime)
    static let paper = Color(light: white, dark: black)
    static let ink = Color(light: black, dark: white)
    /// Sits on the paper: code, tables, output.
    static let sheet = Color(light: RGB(hex: 0xF4F4F4), dark: RGB(hex: 0x161616))
    static let hairline = Color.primary.opacity(0.1)
    static let good = Color(light: RGB(hex: 0x1D7A45), dark: RGB(hex: 0x6FCF8E))
    static let warning = Color(light: RGB(hex: 0x8A5A00), dark: RGB(hex: 0xF2B84B))
    static let bad = Color(light: RGB(hex: 0xB3261E), dark: RGB(hex: 0xFF8A7A))
    static let addedLine = good.opacity(0.14), removedLine = bad.opacity(0.14)

    static let panel: CGFloat = 14
    /// Glass at the bottom of the screen, as round as the field.
    static let glass: CGFloat = 26

    /// The words of the person, in the thread as in the empty field. Nothing is drawn around them.
    static let command = UIFont.TextStyle.title1
    static let caret: CGFloat = 3

    /// Only for something that opens where it was tapped.
    static let quick = Animation.spring(duration: 0.24, bounce: 0.08)

    /// Plain colours: one that looks at its surroundings does so again for every word of the code.
    static func code(_ style: Highlighter.Style, isDark: Bool) -> Color { (isDark ? darkCode : lightCode)[style]! }

    private static let lightCode: [Highlighter.Style: Color] = [
        .comment: Color(RGB(hex: 0x6E6E6E)), .string: Color(RGB(hex: 0x8A5A00)), .number: Color(RGB(hex: 0x1F4FD8)), .keyword: Color(olive), .type: Color(RGB(hex: 0x6A35B8)),
    ]
    private static let darkCode: [Highlighter.Style: Color] = [
        .comment: Color(RGB(hex: 0x9A9A9A)), .string: Color(RGB(hex: 0xF2B84B)), .number: Color(RGB(hex: 0x8FB4FF)), .keyword: Color(lime), .type: Color(RGB(hex: 0xD3B2FF)),
    ]

    static func particle(_ color: RGB) -> SIMD4<Float> { [Float(color.red), Float(color.green), Float(color.blue), 1] }
}

extension Color {
    init(_ color: RGB) { self.init(.sRGB, red: color.red, green: color.green, blue: color.blue) }

    init(light: RGB, dark: RGB) {
        // SwiftUI also asks on the thread where it animates. Tied to the main one, this would end the app there.
        self.init(uiColor: UIColor { @Sendable traits in
            let color = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: color.red, green: color.green, blue: color.blue, alpha: 1)
        })
    }
}

/// The colours of an instant answer. It stands on the paper like all other words, except where the ground is part of the
/// answer: a colour itself, and whether it is day or night somewhere.
struct CardStyle: Equatable {
    let background: RGB
    let isGround: Bool

    init(_ scene: Instant.Scene, isDark: Bool) {
        (background, isGround) = switch scene {
        case .color(let color, _): (color, true)
        // Night looks like the paper itself when the app is dark, and day when it is light.
        case .clock(_, let isNight, _): (isNight ? Theme.black : Theme.white, isNight != isDark)
        default: (isDark ? Theme.black : Theme.white, false)
        }
    }

    var text: Color { Color(background.prefersDarkText ? Theme.black : Theme.white) }
    /// Black or white with opacity, so it stays readable on any colour.
    var secondaryText: Color { text.opacity(background.prefersDarkText ? 0.66 : 0.76) }
}

/// Whose something is: the mark of an agent, a provider or a connector, in the colour of the words next to it. Whoever has none
/// here gets a letter.
struct Glyph: View {
    let id: String
    let name: String
    @ScaledMetric(relativeTo: .body) private var unit: CGFloat = 1
    var size: CGFloat = 22

    private static let others = ["chatgpt": "openai", "gemini": "google", "vibe": "mistral"]

    var body: some View {
        let mark = "Marks/\(Self.others[id] ?? id)"
        Group {
            if UIImage(named: mark) != nil { Image(mark).resizable().scaledToFit() } else {
                // As a text, a list would begin its line under it, and VoiceOver would read it.
                Canvas { $0.draw(Text(name.prefix(1).uppercased()).font(.system(size: size * unit * 0.8, weight: .semibold)), at: CGPoint(x: $1.width / 2, y: $1.height / 2)) }
            }
        }
        .frame(width: size * unit, height: size * unit)
        .accessibilityHidden(true)
    }
}
