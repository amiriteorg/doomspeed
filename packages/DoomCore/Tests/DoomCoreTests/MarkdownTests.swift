import Testing
@testable import DoomCore

@Suite struct Markdown {
    private let sample = """
    # Title

    First *paragraph*
    goes on.

    - one
      more
    - [x] done
      1. nested

    ```swift
    let a = 1

    let b = 2
    ```
    | a | b |
    |---|---|
    | 1 | 2 \\| 3 |

    > quoted
    > twice

    ---
    End
    """

    @Test func blocks() {
        #expect(MarkdownStream(sample).blocks.map(\.content) == [
            .heading(level: 1, "Title"), .paragraph("First *paragraph*\ngoes on."), .item(marker: "•", depth: 0, "one\nmore"),
            .task(isDone: true, depth: 0, "done"), .item(marker: "1.", depth: 1, "nested"), .code(language: "swift", "let a = 1\n\nlet b = 2"),
            .table(header: ["a", "b"], rows: [["1", "2 | 3"]]), .quote("quoted\ntwice"), .rule, .paragraph("End"),
        ])
    }

    @Test func streamingEndsUpTheSame() {
        let whole = MarkdownStream(sample).blocks
        for size in [1, 2, 3, 7, 50] {
            var stream = MarkdownStream()
            var rest = sample[...]
            while !rest.isEmpty { stream.append(String(rest.prefix(size))); rest = rest.dropFirst(size) }
            #expect(stream.blocks == whole, "chunks of \(size)")
            #expect(stream.source == sample)
            #expect(stream.blocks.map(\.id) == Array(0..<whole.count))
        }
    }

    @Test func highlighting() {
        let code = "let x = \"a // b\" // note\nfoo(42)"
        let spans = Highlighter.spans(in: code, language: "swift").map { (String(decoding: Array(code.utf8)[$0.range], as: UTF8.self), $0.style) }
        #expect(spans.map(\.0) == ["let", "\"a // b\"", "// note", "42"])
        #expect(Highlighter.spans(in: code, language: "text").isEmpty)
        #expect(Highlighter.spans(in: "'unclosed \\", language: "js").count == 1)
    }
}
