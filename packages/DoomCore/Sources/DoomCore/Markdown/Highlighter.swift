import Foundation

/// Colours comments, strings, numbers and keywords. One pass, no grammar files.
public enum Highlighter {
    public enum Style: Sendable { case comment, string, number, keyword, type }

    private struct Language {
        var lineComments: [String] = ["//"]
        var hasBlockComments = true
        var quotes: Set<UInt8> = [34, 39, 96]
    }

    private static let keywords: Set<String> = [
        "abstract", "actor", "and", "any", "as", "assert", "async", "await", "break", "case", "catch", "class", "const", "continue", "def", "default",
        "defer", "del", "do", "done", "echo", "elif", "else", "end", "enum", "esac", "except", "export", "extends", "extension", "extern", "false", "fi",
        "final", "finally", "fn", "for", "foreach", "from", "func", "function", "global", "go", "guard", "if", "impl", "implements", "import", "in",
        "init", "inout", "instanceof", "interface", "internal", "is", "lambda", "let", "local", "loop", "match", "mod", "move", "mut", "namespace",
        "new", "nil", "None", "not", "null", "nullptr", "of", "open", "or", "override", "package", "pass", "private", "protected", "protocol", "pub",
        "public", "raise", "range", "readonly", "ref", "rescue", "return", "self", "Self", "some", "static", "struct", "super", "switch", "template",
        "then", "this", "throw", "throws", "trait", "true", "True", "False", "try", "type", "typealias", "typeof", "undefined", "unsafe", "use", "using",
        "var", "virtual", "void", "where", "while", "with", "yield", "SELECT", "FROM", "WHERE", "INSERT", "UPDATE", "DELETE", "JOIN", "ORDER", "GROUP",
        "BY", "AND", "OR", "NOT", "NULL", "CREATE", "TABLE", "INTO", "VALUES", "SET", "ON", "AS", "LIMIT",
    ]

    private static func language(_ name: String) -> Language? {
        switch name.lowercased() {
        case "", "text", "txt", "plain", "plaintext", "output", "console", "log", "markdown", "md": nil
        case "python", "py", "ruby", "rb", "sh", "bash", "zsh", "shell", "fish", "yaml", "yml", "toml", "r", "perl", "make", "makefile", "dockerfile", "elixir", "nix":
            Language(lineComments: ["#"], hasBlockComments: false)
        case "sql", "lua", "haskell", "hs": Language(lineComments: ["--"], hasBlockComments: false)
        case "html", "xml", "svg": Language(lineComments: [], hasBlockComments: false, quotes: [34, 39])
        // A lone apostrophe is a lifetime in Rust, and a letter in the others.
        case "rust", "rs", "json", "jsonc": Language(quotes: [34])
        case "css", "scss": Language(quotes: [34, 39])
        default: Language()
        }
    }

    /// UTF-8 offsets into `code`, in order and without overlaps.
    public static func spans(in code: String, language name: String) -> [(range: Range<Int>, style: Style)] {
        guard let language = language(name) else { return [] }
        var spans: [(Range<Int>, Style)] = []
        var code = code
        code.withUTF8 { bytes in
            let comments = language.lineComments.map { Array($0.utf8) }
            var index = 0
            func starts(with prefix: [UInt8]) -> Bool {
                index + prefix.count <= bytes.count && prefix.indices.allSatisfy { bytes[index + $0] == prefix[$0] }
            }
            while index < bytes.count {
                let byte = bytes[index], start = index
                if comments.contains(where: starts), byte != 35 || index == 0 || bytes[index - 1] <= 32 {
                    while index < bytes.count, bytes[index] != 10 { index += 1 }
                    spans.append((start..<index, .comment))
                } else if language.hasBlockComments, byte == 47, index + 1 < bytes.count, bytes[index + 1] == 42 {
                    index += 2
                    while index < bytes.count, !(bytes[index - 1] == 42 && bytes[index] == 47 && index > start + 2) { index += 1 }
                    index = min(index + 1, bytes.count)
                    spans.append((start..<index, .comment))
                } else if language.quotes.contains(byte) {
                    index += 1
                    // Only backquotes run over several lines. An unclosed quote would otherwise colour the rest of the file.
                    while index < bytes.count, bytes[index] != byte, byte == 96 || bytes[index] != 10 { index += bytes[index] == 92 ? 2 : 1 }
                    index = min(index + 1, bytes.count)
                    spans.append((start..<index, .string))
                } else if isDigit(byte) {
                    while index < bytes.count, isWord(bytes[index]) || (bytes[index] == 46 && index + 1 < bytes.count && isDigit(bytes[index + 1])) { index += 1 }
                    spans.append((start..<index, .number))
                } else if isWord(byte) {
                    while index < bytes.count, isWord(bytes[index]) { index += 1 }
                    let word = String(decoding: bytes[start..<index], as: UTF8.self)
                    if keywords.contains(word) { spans.append((start..<index, .keyword)) }
                    else if byte >= 65, byte <= 90, word.count > 1, word.contains(where: \.isLowercase) { spans.append((start..<index, .type)) }
                } else {
                    index += 1
                }
            }
        }
        return spans
    }

    private static func isDigit(_ byte: UInt8) -> Bool { byte >= 48 && byte <= 57 }
    private static func isWord(_ byte: UInt8) -> Bool { isDigit(byte) || (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122) || byte == 95 || byte >= 128 }
}
