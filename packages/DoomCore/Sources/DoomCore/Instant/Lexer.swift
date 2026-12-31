import Foundation

/// A word, number or symbol, with where it sits in the text.
struct Token: Equatable {
    enum Kind: Equatable {
        case word
        case number(Double)
        case symbol
    }

    var kind: Kind
    /// Lowercased, without diacritics.
    var text: String
    var range: Range<Int>

    var number: Double? {
        if case .number(let value) = kind { value } else { nil }
    }
}

enum Lexer {
    static func tokens(in source: String) -> [Token] {
        let units = Array(source.utf16)
        var tokens: [Token] = []
        var index = 0

        func text(_ range: Range<Int>) -> String {
            String(decoding: units[range], as: UTF16.self)
        }

        while index < units.count {
            let unit = units[index]
            if isSpace(unit) {
                index += 1
            } else if isDigit(unit) || (unit == 46 && index + 1 < units.count && isDigit(units[index + 1])) {
                let start = index
                var seenPoint = false
                while index < units.count {
                    let current = units[index]
                    let nextIsDigit = index + 1 < units.count && isDigit(units[index + 1])
                    if isDigit(current) {
                        index += 1
                    } else if current == 46, !seenPoint, nextIsDigit {
                        seenPoint = true
                        index += 1
                    } else if current == 44, !seenPoint, groupsThousands(units, at: index) {
                        index += 1
                    } else {
                        break
                    }
                }
                let raw = text(start..<index)
                let value = Double(raw.replacingOccurrences(of: ",", with: "")) ?? 0
                tokens.append(Token(kind: .number(value), text: raw, range: start..<index))
            } else if isLetter(unit) {
                let start = index
                while index < units.count, isLetter(units[index]) || isApostrophe(units[index]) { index += 1 }
                let folded = fold(text(start..<index))
                tokens.append(Token(kind: .word, text: folded, range: start..<index))
            } else {
                tokens.append(Token(kind: .symbol, text: text(index..<index + 1), range: index..<index + 1))
                index += 1
            }
        }
        return tokens
    }

    static func fold(_ text: String) -> String {
        // Most words have nothing to fold but their case.
        if text.utf8.allSatisfy({ $0 < 128 }) { return text.lowercased() }
        return text.replacingOccurrences(of: "’", with: "'")
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func groupsThousands(_ units: [UInt16], at comma: Int) -> Bool {
        guard comma + 3 < units.count, units[(comma + 1)...(comma + 3)].allSatisfy(isDigit) else { return false }
        return comma + 4 >= units.count || !isDigit(units[comma + 4])
    }

    private static func isSpace(_ unit: UInt16) -> Bool { unit == 32 || unit == 9 || unit == 10 || unit == 13 || unit == 0xA0 }
    private static func isDigit(_ unit: UInt16) -> Bool { unit >= 48 && unit <= 57 }
    private static func isApostrophe(_ unit: UInt16) -> Bool { unit == 39 || unit == 0x2019 }

    private static func isLetter(_ unit: UInt16) -> Bool {
        if unit < 128 { return (unit >= 65 && unit <= 90) || (unit >= 97 && unit <= 122) }
        guard let scalar = Unicode.Scalar(unit) else { return false }
        return CharacterSet.letters.contains(scalar)
    }
}

/// Walks the tokens of a question and remembers which ones made sense.
struct Reader {
    let tokens: [Token]
    private(set) var position = 0
    private(set) var understood: [Range<Int>] = []

    init(_ tokens: [Token]) { self.tokens = tokens }

    var isAtEnd: Bool { position >= tokens.count }
    var current: Token? { position < tokens.count ? tokens[position] : nil }
    var remaining: ArraySlice<Token> { tokens[position...] }

    /// Takes the token without marking it: a filler word such as "is".
    mutating func skip() { position += 1 }

    mutating func take(_ count: Int = 1) {
        for token in tokens[position..<min(position + count, tokens.count)] { understood.append(token.range) }
        position += count
    }

    /// Takes a phrase of whole words when it comes next.
    mutating func take(phrase: String) -> Bool {
        let words = phrase.split(separator: " ")
        guard matches(words) else { return false }
        take(words.count)
        return true
    }

    mutating func take(anyOf phrases: [String]) -> String? {
        for phrase in phrases where take(phrase: phrase) { return phrase }
        return nil
    }

    mutating func skip(anyOf words: Set<String>) {
        while let token = current, words.contains(token.text) { skip() }
    }

    private func matches(_ words: [Substring]) -> Bool {
        guard position + words.count <= tokens.count else { return false }
        for (offset, word) in words.enumerated() where tokens[position + offset].text != word { return false }
        return true
    }

    /// True when all that is left is the word being typed right now, which can still turn into something known.
    func isTypingLastWord(in source: String) -> Bool {
        position == tokens.count - 1 && tokens[position].range.upperBound == source.utf16.count
            && tokens[position].kind == .word
    }
}
