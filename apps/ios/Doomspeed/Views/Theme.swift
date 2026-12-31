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
        self.init(uiColor: UIColor { traits in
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

/// Every agent and provider gets a small picture made of dots. They are our own drawings, not anybody's logo.
struct Glyph: View {
    let id: String
    let name: String
    @ScaledMetric(relativeTo: .body) private var unit: CGFloat = 1
    var size: CGFloat = 18

    var body: some View {
        let rows = Self.rows(id: id, name: name)
        Canvas { context, canvas in
            let cells = CGFloat(max(rows.count, rows.first?.count ?? 1)), cell = canvas.width / cells
            let inset = CGPoint(x: (cells - CGFloat(rows[0].count)) / 2, y: (cells - CGFloat(rows.count)) / 2)
            var path = Path()
            for (y, row) in rows.enumerated() {
                for (x, mark) in row.enumerated() where mark == "#" {
                    path.addEllipse(in: CGRect(x: (CGFloat(x) + inset.x) * cell, y: (CGFloat(y) + inset.y) * cell, width: cell * 0.86, height: cell * 0.86))
                }
            }
            context.fill(path, with: .foreground)
        }
        .frame(width: size * unit, height: size * unit)
        .accessibilityHidden(true)
    }

    private static func rows(id: String, name: String) -> [String] {
        if let drawn = drawings[id] { return drawn }
        let letter = name.uppercased().first { letters[$0] != nil } ?? "A"
        return letters[letter]!.split(separator: " ").map { String($0).replacingOccurrences(of: "1", with: "#") }
    }

    private static let drawings: [String: [String]] = [
        "claude": ["#.....#", ".#...#.", "..#.#..", "...#...", "..#.#..", ".#...#.", "#.....#"],
        "codex": ["#......", ".#.....", "..#....", ".#.....", "#......", ".......", "...####"],
        "opencode": ["#######", "#.....#", "#.###.#", "#.###.#", "#.###.#", "#.....#", "#######"],
        "cursor": ["#......", "###....", "#####..", "#######", ".####..", "..##...", "...#..."],
        "antigravity": ["...#...", "..###..", ".#####.", "...#...", ".......", "#######", "......."],
        "copilot": [".#####.", "#######", "#..#..#", "#..#..#", "###.###", ".#####.", "..#.#.."],
        "pi": ["#######", ".#...#.", ".#...#.", ".#...#.", ".#...#.", ".#...#.", "##...##"],
        "hermes": ["......#", "....###", "..#####", "######.", "..####.", "....##.", "......."],
        "goose": ["..##...", ".####..", "###.#..", "....##.", "..####.", ".######", "..####."],
    ]

    private static let letters: [Character: String] = [
        "A": "01110 10001 11111 10001 10001", "B": "11110 10001 11110 10001 11110", "C": "01111 10000 10000 10000 01111",
        "D": "11110 10001 10001 10001 11110", "E": "11111 10000 11110 10000 11111", "F": "11111 10000 11110 10000 10000",
        "G": "01111 10000 10011 10001 01111", "H": "10001 10001 11111 10001 10001", "I": "11111 00100 00100 00100 11111",
        "J": "00111 00001 00001 10001 01110", "K": "10001 10010 11100 10010 10001", "L": "10000 10000 10000 10000 11111",
        "M": "10001 11011 10101 10001 10001", "N": "10001 11001 10101 10011 10001", "O": "01110 10001 10001 10001 01110",
        "P": "11110 10001 11110 10000 10000", "Q": "01110 10001 10101 10010 01101", "R": "11110 10001 11110 10010 10001",
        "S": "01111 10000 01110 00001 11110", "T": "11111 00100 00100 00100 00100", "U": "10001 10001 10001 10001 01110",
        "V": "10001 10001 10001 01010 00100", "W": "10001 10001 10101 11011 10001", "X": "10001 01010 00100 01010 10001",
        "Y": "10001 01010 00100 00100 00100", "Z": "11111 00010 00100 01000 11111",
    ]
}
