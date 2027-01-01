import Foundation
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
            .task(isDone: true, depth: 0, "done"), .item(marker: "1.", depth: 1, "nested"), .code("let a = 1\n\nlet b = 2", "swift"),
            .table(header: ["a", "b"], rows: [["1", "2 | 3"]]), .quote("quoted\ntwice"), .rule, .paragraph("End"),
        ])
    }

    @Test func streamingEndsUpTheSame() {
        let whole = MarkdownStream(sample).blocks
        for size in [1, 2, 3, 7, 50] {
            let stream = arriving(sample, size)
            #expect(stream.blocks == whole, "chunks of \(size)")
            #expect(stream.source == sample)
            #expect(stream.blocks.map(\.id) == Array(0..<whole.count))
        }
    }

    /// What is on the screen in the middle of an answer is what the text so far says, no matter how it arrived.
    @Test(arguments: [
        "- one\n  # not a title\n# Title\n- two\n  goes on\n\n  and on\n3. three\n", "| a | b |\n- | -\n| 1 | 2 |\n- item\n", "text\n- - -\n1. a\n12) b\n",
        "```\n\n\n``\n````\n~~~ x y\n  ```\n~~~\nafter", "- item\n  ```js\n  a\n    b\n c\n  ```\n- next\n", "> # a\n> - b\n- c\n> d", "#\n# \n#a\n####### b\n", "```a`b\nx\n", "a\r\n\r\n- b\r\n```\r\nc\rd\r\n```\r\n",
        "x\r\r\n\r\r\n\r\ny\r\n- q\r\r\n- r\r\n```\r\nc\r\r\nd\r\n```\r",
    ]) func everyMoment(_ text: String) {
        var stream = MarkdownStream(), sofar = ""
        // The network can cut between the two halves of a line's end.
        for character in (text + sample).unicodeScalars {
            stream.append(String(character))
            sofar.unicodeScalars.append(character)
            #expect(stream.blocks == MarkdownStream(sofar).blocks, "after \(sofar.debugDescription)")
            #expect(stream.last == stream.blocks.last)
        }
    }

    @Test func blocksThatLookAlike() {
        #expect(MarkdownStream("- one\n  # not a title\n# Title\n").blocks.map(\.content) == [.item(marker: "•", depth: 0, "one\n# not a title"), .heading(level: 1, "Title")])
        #expect(MarkdownStream("| a | b |\n- | -\n| 1 | 2 |").blocks.map(\.content) == [.table(header: ["a", "b"], rows: [["1", "2"]])])
        #expect(MarkdownStream("|a \\| ü|\t \\\\ | \\x\n|-|-|\n| 1 |  | 3 |\n|\n").blocks.map(\.content) == [.table(header: ["a | ü", "\\\\", "\\x"], rows: [["1", "", "3"], ["", "", ""]])])
        #expect(MarkdownStream("- x\n  ```js\n  a\n    b\n c\n  ```").blocks.map(\.content) == [.item(marker: "•", depth: 0, "x"), .code("a\n  b\nc", "js")])
        #expect(MarkdownStream("```\n\n\n").blocks.map(\.content) == [.code("\n", "")])
        #expect(MarkdownStream("one\r\n\r\n```\r\ntwo\rthree\r\n```\r\n").blocks.map(\.content) == [.paragraph("one"), .code("two\rthree", "")])
        #expect(MarkdownStream("|\u{3000}名\u{3000}|\n|-|-|\n").blocks.map(\.content) == [.table(header: ["名"], rows: [])])
    }

    @Test(.timeLimit(.minutes(1))) func quotesBehindATab() async {
        // Reading forever can't be cancelled, only left alone.
        let (contents, read) = AsyncStream<[MarkdownBlock.Content]>.makeStream()
        Task.detached { read.yield(MarkdownStream("one\n\t> two\n \t > three").blocks.map(\.content)) }
        for await content in contents {
            #expect(content == [.paragraph("one"), .quote("two\nthree")])
            break
        }
    }

    /// Whatever isn't read for marks would have come out as it is.
    @Test func wordsWithoutMarks() throws {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible)
        let parts = ["a", "B", "7", " ", "  ", "\n", "\t", ".", ",", "(", ")", "]", "!", "#", "- ", "1. ", "> ", "|", "$", "\"", "'", "/", "+", "=", "{", "^", "%", "?", ";", "é", "漢", "👍🏽",
                     "*", "_", "`", "~", "[", "<", "&", "\\", ":", "@", "www.", "https://", "\r", "\0", "ww"]
        var plain = 0
        for _ in 0..<20_000 {
            let text = (0..<Int.random(in: 1...8)).map { _ in parts.randomElement()! }.joined()
            guard !InlineMarks.canBe(in: text) else { continue }
            plain += 1
            #expect(try AttributedString(markdown: text, options: options) == AttributedString(text), "\(text.debugDescription)")
        }
        #expect(plain > 1000)
        #expect(["a *b*", "a_b", "`a`", "~~a~~", "[a](b)", "<b>", "&amp;", "\\*", "http://a", "a@b.c", "www.a.b"].allSatisfy(InlineMarks.canBe))
    }

    /// Finished pieces of long code stay as they are, and together they look like the whole.
    @Test func codeInPieces() {
        let part = "/* a\n b */ let `x\ny` = 'it\\\n is' // `\n\"open\nif Foo.bar(1.5) { return \"é\" }\n\n"
        for shift in 0..<CodeText.lines {
            let code = String(repeating: "\n", count: shift) + String(repeating: part, count: 20) + "/* never closed\n  \n" + String(repeating: "a 1\n", count: 30) + "end"
            let stream = arriving("```js\n\(code)\n```", 40)
            guard case .code(let text) = stream.last?.content else { Issue.record("no code"); return }
            #expect(text.text == code)
            #expect(text.pieces.count > 5 && text.pieces.allSatisfy { $0.text.split(separator: "\n", omittingEmptySubsequences: false).count <= CodeText.lines })
            #expect(text.pieces.map(\.id) == Array(text.pieces.indices))
            let pieces = text.pieces.map { styles($0.text, Highlighter.spans(in: $0.text, language: "js", within: $0.within)) }
            #expect(pieces.joined(separator: ["-"]).elementsEqual(styles(code, Highlighter.spans(in: code, language: "js"))), "moved by \(shift)")
        }
    }

    /// One letter for each byte. The end of a line has no colour that anyone could see.
    private func styles(_ code: String, _ spans: [(range: Range<Int>, style: Highlighter.Style)]) -> [String] {
        var styles = Array(repeating: "-", count: code.utf8.count)
        for (range, style) in spans { for index in range { styles[index] = "\(style)" } }
        for (index, byte) in code.utf8.enumerated() where byte == 10 { styles[index] = "-" }
        return styles
    }

    private func arriving(_ text: String, _ size: Int) -> MarkdownStream {
        var stream = MarkdownStream(), rest = text[...]
        while !rest.isEmpty { stream.append(String(rest.prefix(size))); rest = rest.dropFirst(size) }
        return stream
    }

    @Test func highlighting() {
        let code = "let x = \"a // b\" // note\nfoo(42)"
        let spans = Highlighter.spans(in: code, language: "swift").map { (String(decoding: Array(code.utf8)[$0.range], as: UTF8.self), $0.style) }
        #expect(spans.map(\.0) == ["let", "\"a // b\"", "// note", "42"])
        #expect(Highlighter.spans(in: code, language: "text").isEmpty)
        #expect(Highlighter.spans(in: "Aβ AB", language: "js").map(\.style) == [.type])
        #expect(Highlighter.spans(in: "'unclosed \\", language: "js").count == 1)
    }
}

private extension MarkdownBlock.Content {
    static func code(_ text: String, _ language: String) -> Self {
        var code = CodeText(language: language)
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) { code.add(line) }
        return .code(code)
    }
}
