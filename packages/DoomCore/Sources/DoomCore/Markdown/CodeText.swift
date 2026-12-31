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

    public init(language: String) { self.language = language }

    public var text: String { pieces.map(\.text).joined(separator: "\n") }

    mutating func add(_ line: Substring) {
        if let last = pieces.last, lines == Self.lines {
            pieces.append(Piece(id: last.id + 1, text: String(line), within: Highlighter.end(of: last.text, language: language, within: last.within)))
            lines = 1
        } else {
            if pieces.isEmpty { pieces.append(Piece(id: 0, text: String(line), within: nil)) } else { pieces[pieces.count - 1].text += "\n" + line }
            lines += 1
        }
    }
}
