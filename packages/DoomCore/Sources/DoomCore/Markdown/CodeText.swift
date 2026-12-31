/// Code in pieces of a few lines each.
///
/// Only the last piece ever changes, so the ones before it are coloured, laid out and drawn once.
public struct CodeText: Sendable, Equatable {
    public struct Piece: Sendable, Equatable, Identifiable {
        public let id: Int
        public fileprivate(set) var text: String
        /// What began in an earlier piece and goes on in this one.
        public let within: Highlighter.Within?
    }

    /// Enough that long code doesn't become many views, and little enough to lay out while the next words are on their way.
    static let lines = 8

    public let language: String
    public private(set) var pieces: [Piece] = []
    private var lines = 0
    /// What the next piece begins in.
    private var end: Highlighter.Within?

    public init(language: String) { self.language = language }

    public var text: String { pieces.map(\.text).joined(separator: "\n") }

    mutating func add(_ line: Substring) {
        put(line)
        // Read once here, and not again for every letter of the line after it.
        if lines == Self.lines, let last = pieces.last { end = Highlighter.end(of: last.text, language: language, within: last.within) }
    }

    /// With a line that is still arriving.
    func with(_ line: Substring) -> CodeText {
        var code = self
        code.put(line)
        return code
    }

    private mutating func put(_ line: Substring) {
        if pieces.isEmpty || lines == Self.lines {
            pieces.append(Piece(id: pieces.count, text: String(line), within: end))
            lines = 1
        } else {
            pieces[pieces.count - 1].text += "\n" + line
            lines += 1
        }
    }
}
