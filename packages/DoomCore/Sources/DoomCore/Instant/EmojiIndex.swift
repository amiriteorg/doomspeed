import Foundation

/// Finds the emoji for a word from the Unicode names that ship with the system.
final class EmojiIndex: Sendable {
    static let shared = EmojiIndex()

    private let byName: [String: String]

    private init() {
        var names: [String: String] = [:]
        let ranges: [ClosedRange<UInt32>] = [0x2600...0x27BF, 0x1F300...0x1F64F, 0x1F680...0x1F6FF, 0x1F900...0x1F9FF, 0x1FA70...0x1FAFF]
        for range in ranges {
            for value in range {
                guard let scalar = Unicode.Scalar(value), scalar.properties.isEmoji, !scalar.properties.isEmojiModifier,
                      let name = scalar.properties.name?.lowercased() else { continue }
                let emoji = scalar.properties.isEmojiPresentation ? String(scalar) : String(scalar) + "\u{FE0F}"
                names[name] = emoji
            }
        }
        // Faces read best as a drawing, so "cat" means the cat's face.
        for (name, emoji) in names where name.hasSuffix(" face") {
            let short = String(name.dropLast(5))
            if !short.contains(" ") { names[short] = emoji }
        }
        for (word, name) in Self.everyday { names[word] = names[name] }
        byName = names
    }

    private static let everyday = [
        "heart": "heavy black heart", "smile": "smiling face with smiling eyes", "smiley": "smiling face with open mouth",
        "pizza": "slice of pizza", "poop": "pile of poo", "thumbs up": "thumbs up sign", "sun": "black sun with rays",
        "star": "white medium star", "house": "house building", "car": "automobile", "coffee": "hot beverage", "tree": "deciduous tree",
        "flower": "sunflower", "burger": "hamburger", "ufo": "flying saucer", "alien": "extraterrestrial alien", "earth": "earth globe europe-africa",
        "phone": "mobile phone", "computer": "personal computer", "laptop": "personal computer", "plane": "airplane", "boat": "sailboat",
        "cake": "birthday cake", "apple": "red apple", "moon": "crescent moon", "dinosaur": "sauropod", "robot": "robot face",
        "monkey": "monkey face", "lion": "lion face", "diamond": "gem stone", "money": "money bag", "music": "multiple musical notes",
        "rainbow": "rainbow", "whale": "spouting whale", "cherry": "cherries", "avocado": "avocado", "party": "party popper",
    ]

    func emoji(for name: String) -> String? {
        if let exact = byName[name] { return exact }
        if name.hasSuffix("s") { return byName[String(name.dropLast())] }
        return nil
    }
}
