import Foundation

public struct MarkdownBlock: Sendable, Equatable, Identifiable {
    public enum Content: Sendable, Equatable {
        case paragraph(String)
        case heading(level: Int, String)
        case code(CodeText)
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
    /// The code that the next line belongs to.
    private var fence: Fence?
    /// What isn't settled yet. In code it is only the line that is still arriving.
    private var tail = ""
    private var tailBlocks: [MarkdownBlock] = []

    public init(_ source: String = "") { append(source) }

    public var blocks: [MarkdownBlock] { settled + tailBlocks }
    public var last: MarkdownBlock? { tailBlocks.last ?? settled.last }
    public var isEmpty: Bool { settled.isEmpty && tailBlocks.isEmpty }

    public mutating func append(_ text: String) {
        guard !text.isEmpty else { return }
        source += text
        // Some lines end with two characters. Together they are one end, also when they come one by one.
        if text.utf8.first == 10, tail.utf8.last == 13 { tail.unicodeScalars.removeLast() }
        tail += text.utf8.contains(13) ? text.replacing("\r\n", with: "\n") : text
        var rest = tail[...]
        while fence == nil ? settleWords(&rest) : settleCode(&rest) {}
        if rest.startIndex > tail.startIndex { tail = String(rest) }
        tailBlocks = if let fence { [MarkdownBlock(id: settled.count, content: .code(fence.code(with: tail[...])))] } else { MarkdownParser.parse(tail[...], firstID: settled.count) }
    }

    /// Goes on until a fence opens, which is when it returns true. Without one it stops at the start of the last passage.
    private mutating func settleWords(_ rest: inout Substring) -> Bool {
        var start = rest.startIndex, split = start
        var previousIsBlank = false
        while start < rest.endIndex {
            let end = rest[start...].utf8.firstIndex(of: 10)
            let line = rest[start..<(end ?? rest.endIndex)]
            let trimmed = line.drop { $0 == " " || $0 == "\t" }
            if previousIsBlank, !trimmed.isEmpty { split = start }
            // The rest of a line can change what it is.
            guard let end else { break }
            let next = rest.utf8.index(after: end)
            if let marker = MarkdownParser.fence(trimmed) {
                settled += MarkdownParser.parse(rest[..<start], firstID: settled.count)
                fence = Fence(marker: String(marker), indent: line.count - trimmed.count, code: CodeText(language: MarkdownParser.language(trimmed, marker)))
                rest = rest[next...]
                return true
            }
            if MarkdownParser.startsBlock(line, trimmed) { split = start }
            previousIsBlank = trimmed.isEmpty
            start = next
        }
        settled += MarkdownParser.parse(rest[..<split], firstID: settled.count)
        rest = rest[split...]
        return false
    }

    /// Goes on until the fence closes, which is when it returns true.
    private mutating func settleCode(_ rest: inout Substring) -> Bool {
        guard var open = fence.take() else { return false }
        while let end = rest.utf8.firstIndex(of: 10) {
            let line = rest[..<end]
            rest = rest[rest.utf8.index(after: end)...]
            if open.isClosed(by: line) {
                settled.append(MarkdownBlock(id: settled.count, content: .code(open.code)))
                return true
            }
            open.code.add(open.content(of: line))
        }
        fence = open
        return false
    }

    private struct Fence: Sendable, Equatable {
        let marker: String
        let indent: Int
        var code: CodeText

        func isClosed(by line: Substring) -> Bool {
            let line = line.drop { $0 == " " || $0 == "\t" }
            return line.hasPrefix(marker) && line.allSatisfy { $0 == marker.first || $0.isWhitespace }
        }

        /// Code inside a list is indented with it.
        func content(of line: Substring) -> Substring { line.dropFirst(line.prefix(indent).prefix { $0 == " " || $0 == "\t" }.count) }

        func code(with last: Substring) -> CodeText {
            let line = content(of: last)
            return line.isEmpty || isClosed(by: last) ? code : code.with(line)
        }
    }
}

/// Marks inside a passage: emphasis, code, links.
public enum InlineMarks {
    /// False if a text can only mean itself. Asking takes a tenth of the time that reading it for marks does.
    public static func canBe(in text: String) -> Bool {
        text.utf8.contains { byte in
            switch byte {
            // * _ ` ~ [ < & \ and what makes an address without them: a colon or an at sign.
            case 42, 95, 96, 126, 91, 60, 38, 92, 58, 64, 13, 0: true
            default: false
            }
        } || text.contains("www.")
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

    static func language(_ line: Substring, _ marker: Substring) -> String { line.dropFirst(marker.count).split(separator: " ").first.map(String.init) ?? "" }

    /// Whether a line begins a block wherever it stands. One that looks like an item can also be the line below a table's header.
    static func startsBlock(_ line: Substring, _ trimmed: Substring) -> Bool {
        if trimmed.startIndex == line.startIndex, heading(trimmed) != nil { return true }
        return item(trimmed) != nil && !isDivider(line)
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

        let lines = text.utf8.split(separator: 10, omittingEmptySubsequences: false).map(Substring.init)
        var index = 0
        while index < lines.count {
            let line = lines[index]
            let trimmed = line.drop { $0 == " " || $0 == "\t" }
            let indent = line.count - trimmed.count

            if let marker = fence(trimmed) {
                // Its lines are read by the stream, so this one hasn't ended yet and is the last.
                flush()
                add(.code(CodeText(language: language(trimmed, marker))))
                break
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
                    let next = lines[index].drop { $0 == " " || $0 == "\t" }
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

    /// Runs over the whole table for every piece of it that arrives, so it looks at bytes.
    private static func cells(_ line: Substring) -> [String] {
        var cells: [String] = [], cell: [UInt8] = []
        var isEscaped = false
        func trimmed(_ bytes: [UInt8]) -> String { String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces) }
        for byte in line.utf8.drop(while: { $0 != 124 }).dropFirst() {
            if isEscaped {
                if byte != 124 { cell.append(92) }
                cell.append(byte)
                isEscaped = false
            } else if byte == 92 { isEscaped = true } else if byte == 124 {
                cells.append(trimmed(cell))
                cell.removeAll(keepingCapacity: true)
            } else { cell.append(byte) }
        }
        let last = trimmed(cell)
        if !last.isEmpty { cells.append(last) }
        return cells
    }
}
