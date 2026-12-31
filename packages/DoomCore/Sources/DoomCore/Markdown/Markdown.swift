import Foundation

public struct MarkdownBlock: Sendable, Equatable, Identifiable {
    public enum Content: Sendable, Equatable {
        case paragraph(String)
        case heading(level: Int, String)
        case code(language: String, String)
        case item(marker: String, depth: Int, String)
        case task(isDone: Bool, depth: Int, String)
        case quote(String)
        case table(header: [String], rows: [[String]])
        case rule
    }

    public var id: Int
    public var content: Content
}

/// Turns streamed Markdown into blocks without going back over what is already finished.
///
/// Text only ever changes at its end, so everything before the last safe break is parsed once and kept.
public struct MarkdownStream: Sendable, Equatable {
    public private(set) var source = ""
    private var settled: [MarkdownBlock] = []
    private var tail = ""
    private var tailBlocks: [MarkdownBlock] = []

    public init(_ source: String = "") { append(source) }

    public var blocks: [MarkdownBlock] { settled + tailBlocks }
    public var isEmpty: Bool { settled.isEmpty && tailBlocks.isEmpty }

    public mutating func append(_ text: String) {
        guard !text.isEmpty else { return }
        source += text
        tail += text
        if let split = Self.lastSafeBreak(in: tail) {
            settled += MarkdownParser.parse(tail[..<split], firstID: settled.count)
            tail = String(tail[split...])
        }
        tailBlocks = MarkdownParser.parse(tail[...], firstID: settled.count)
    }

    /// The start of the last passage: after a blank line, outside a code fence, and not inside a list or table that may go on.
    private static func lastSafeBreak(in text: String) -> String.Index? {
        var fence: Substring?
        var split: String.Index?
        var previousIsBlank = false
        var start = text.startIndex
        while start < text.endIndex {
            let end = text[start...].firstIndex(of: "\n") ?? text.endIndex
            let line = text[start..<end]
            let trimmed = line.drop { $0 == " " || $0 == "\t" }
            if let open = fence {
                if trimmed.hasPrefix(open), trimmed.allSatisfy({ $0 == open.first || $0.isWhitespace }) { fence = nil }
                previousIsBlank = false
            } else {
                if previousIsBlank, !trimmed.isEmpty, start > text.startIndex { split = start }
                if let marker = MarkdownParser.fence(trimmed) { fence = marker }
                previousIsBlank = trimmed.isEmpty
            }
            guard end < text.endIndex else { break }
            start = text.index(after: end)
        }
        return split
    }
}

enum MarkdownParser {
    static func fence(_ line: Substring) -> Substring? {
        for character in ["`", "~"] as [Character] {
            let run = line.prefix { $0 == character }
            if run.count >= 3, character == "~" || !line.dropFirst(run.count).contains("`") { return run }
        }
        return nil
    }

    static func parse(_ text: Substring, firstID: Int) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        var paragraph: [Substring] = []
        func add(_ content: MarkdownBlock.Content) { blocks.append(MarkdownBlock(id: firstID + blocks.count, content: content)) }
        func flush() {
            guard !paragraph.isEmpty else { return }
            add(.paragraph(paragraph.joined(separator: "\n")))
            paragraph = []
        }

        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var index = 0
        while index < lines.count {
            let line = lines[index]
            let trimmed = line.drop { $0 == " " || $0 == "\t" }
            let indent = line.count - trimmed.count

            if let marker = fence(trimmed) {
                flush()
                let language = trimmed.dropFirst(marker.count).split(separator: " ").first.map(String.init) ?? ""
                var code: [Substring] = []
                index += 1
                while index < lines.count {
                    let candidate = lines[index].drop { $0 == " " || $0 == "\t" }
                    if candidate.hasPrefix(marker), candidate.allSatisfy({ $0 == marker.first || $0.isWhitespace }) { break }
                    // Code inside a list is indented with it.
                    let extra = lines[index].prefix(indent).prefix { $0 == " " || $0 == "\t" }.count
                    code.append(lines[index].dropFirst(extra))
                    index += 1
                }
                if index >= lines.count, code.last?.isEmpty == true { code.removeLast() }
                add(.code(language: language, code.joined(separator: "\n")))
                index += 1
                continue
            }
            if trimmed.isEmpty {
                flush()
                index += 1
                continue
            }
            if let (level, title) = heading(trimmed) {
                flush()
                add(.heading(level: level, title))
            } else if isRule(trimmed) {
                flush()
                add(.rule)
            } else if trimmed.hasPrefix(">") {
                flush()
                var quote: [Substring] = []
                while index < lines.count {
                    let next = lines[index].drop { $0 == " " }
                    guard next.hasPrefix(">") else { break }
                    quote.append(next.dropFirst().first == " " ? next.dropFirst(2) : next.dropFirst())
                    index += 1
                }
                add(.quote(quote.joined(separator: "\n")))
                continue
            } else if trimmed.hasPrefix("|"), index + 1 < lines.count, isDivider(lines[index + 1]) {
                flush()
                let header = cells(trimmed)
                var rows: [[String]] = []
                index += 2
                while index < lines.count, lines[index].drop(while: { $0 == " " }).hasPrefix("|") {
                    let row = cells(lines[index].drop { $0 == " " })
                    // Uneven rows are common while a table is still arriving.
                    rows.append((0..<header.count).map { $0 < row.count ? row[$0] : "" })
                    index += 1
                }
                add(.table(header: header, rows: rows))
                continue
            } else if let (marker, rest) = item(trimmed) {
                flush()
                var body = [rest]
                // Lines indented under an item belong to it.
                while index + 1 < lines.count {
                    let next = lines[index + 1], inner = next.drop { $0 == " " || $0 == "\t" }
                    guard !inner.isEmpty, next.count - inner.count > indent, item(inner) == nil, fence(inner) == nil else { break }
                    body.append(inner)
                    index += 1
                }
                let text = body.joined(separator: "\n"), depth = min(indent / 2, 6)
                if text.hasPrefix("[ ] ") { add(.task(isDone: false, depth: depth, String(text.dropFirst(4)))) }
                else if text.lowercased().hasPrefix("[x] ") { add(.task(isDone: true, depth: depth, String(text.dropFirst(4)))) }
                else { add(.item(marker: marker, depth: depth, text)) }
            } else {
                paragraph.append(trimmed)
            }
            index += 1
        }
        flush()
        return blocks
    }

    private static func heading(_ line: Substring) -> (Int, String)? {
        let level = line.prefix { $0 == "#" }.count
        guard (1...6).contains(level), line.dropFirst(level).first == " " else { return nil }
        return (level, line.dropFirst(level).trimmingCharacters(in: CharacterSet(charactersIn: " #")))
    }

    private static func isRule(_ line: Substring) -> Bool {
        let marks = line.filter { !$0.isWhitespace }
        guard marks.count >= 3, let first = marks.first, "-*_".contains(first) else { return false }
        return marks.allSatisfy { $0 == first }
    }

    private static func item(_ line: Substring) -> (String, Substring)? {
        if let first = line.first, "-*+".contains(first), line.dropFirst().first == " " { return ("•", line.dropFirst(2)) }
        let digits = line.prefix { $0.isASCII && $0.isNumber }
        guard (1...4).contains(digits.count) else { return nil }
        let rest = line.dropFirst(digits.count)
        guard let mark = rest.first, mark == "." || mark == ")", rest.dropFirst().first == " " else { return nil }
        return ("\(digits).", rest.dropFirst(2))
    }

    private static func isDivider(_ line: Substring) -> Bool {
        let trimmed = line.filter { !$0.isWhitespace }
        return trimmed.contains("-") && trimmed.contains("|") && trimmed.allSatisfy { "|-:".contains($0) }
    }

    private static func cells(_ line: Substring) -> [String] {
        var cells: [String] = [], cell = ""
        var isEscaped = false
        for character in line.trimmingCharacters(in: .whitespaces).dropFirst() {
            if isEscaped { cell += character == "|" ? "|" : "\\\(character)"; isEscaped = false }
            else if character == "\\" { isEscaped = true }
            else if character == "|" { cells.append(cell.trimmingCharacters(in: .whitespaces)); cell = "" }
            else { cell.append(character) }
        }
        let last = cell.trimmingCharacters(in: .whitespaces)
        if !last.isEmpty { cells.append(last) }
        return cells
    }
}
