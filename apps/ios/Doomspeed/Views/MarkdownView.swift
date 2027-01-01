import DoomCore
import SwiftUI
import UIKit

/// The rows of a text. A row is a passage of a few blocks: finished ones answer for all of their blocks at once, and those
/// that aren't on the screen aren't built.
struct MarkdownView: View {
    let id: RowID
    let stream: MarkdownStream
    let isGrowing: Bool
    let above: CGFloat

    private static let passage = 6

    var body: some View {
        let blocks = stream.blocks
        ForEach(stride(from: 0, to: blocks.count, by: Self.passage).map { RowID(turn: id.turn, part: id.part, block: $0) }, id: \.self) { row in
            let start = row.block, end = min(start + Self.passage, blocks.count)
            Passage(blocks: blocks[start..<end], above: start == 0 ? above : Self.gap(blocks[start - 1].content, blocks[start].content), isGrowing: isGrowing && end == blocks.count).equatable()
        }
    }

    private struct Passage: View, Equatable {
        let blocks: ArraySlice<MarkdownBlock>
        let above: CGFloat
        let isGrowing: Bool

        var body: some View {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(blocks.indices, id: \.self) { index in
                    // Finished blocks compare equal and are skipped, so only the last one is laid out while text arrives.
                    BlockView(content: blocks[index].content, isGrowing: isGrowing && index == blocks.indices.last)
                        .equatable()
                        .padding(.top, index == blocks.startIndex ? above : gap(blocks[index - 1].content, blocks[index].content))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Code and tables have no place for the caret, so it stands below them.
    static func endsInWords(_ stream: MarkdownStream) -> Bool {
        switch stream.last?.content { case .code, .table, .rule, nil: false; default: true }
    }

    private static func gap(_ last: MarkdownBlock.Content, _ next: MarkdownBlock.Content) -> CGFloat {
        switch (last, next) {
        case (.item, .item), (.task, .task): 8
        case (_, .heading): 22
        case (.heading, _): 8
        default: 14
        }
    }
}

private struct BlockView: View, Equatable {
    let content: MarkdownBlock.Content
    let isGrowing: Bool

    var body: some View {
        switch content {
        case .paragraph(let text):
            Words(text: Self.inline(text), isGrowing: isGrowing).font(.body).lineSpacing(3)
        case .heading(let level, let text):
            Words(text: Self.inline(text), isGrowing: isGrowing)
                .font((level == 1 ? Font.title2 : level == 2 ? .title3 : .headline).weight(.semibold))
                .accessibilityAddTraits(.isHeader)
        case .code(let code): CodeBlock(code: code)
        case .item(let marker, let depth, let text):
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                Text(marker).foregroundStyle(.secondary).monospacedDigit().frame(minWidth: 14, alignment: .trailing)
                Words(text: Self.inline(text), isGrowing: isGrowing).lineSpacing(3)
            }
            .font(.body)
            .padding(.leading, CGFloat(depth) * 22)
        case .task(let isDone, let depth, let text):
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                Image(systemName: isDone ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isDone ? AnyShapeStyle(Theme.good) : AnyShapeStyle(.secondary))
                    .accessibilityLabel(isDone ? "Done" : "Not done")
                Words(text: Self.inline(text), isGrowing: isGrowing).lineSpacing(3)
            }
            .font(.body)
            .padding(.leading, CGFloat(depth) * 22)
        case .quote(let text):
            Words(text: Self.inline(text), isGrowing: isGrowing)
                .font(.body).lineSpacing(3).foregroundStyle(.secondary)
                .padding(.leading, 14)
                .overlay(alignment: .leading) { Rectangle().fill(Theme.hairline).frame(width: 2) }
        case .table(let header, let rows): TableBlock(header: header, rows: rows)
        case .rule: Divider().padding(.vertical, 6)
        }
    }

    static func inline(_ text: String) -> AttributedString {
        // Most cells of a table and many passages are only words.
        guard InlineMarks.canBe(in: text) else { return AttributedString(text) }
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible)
        guard var result = try? AttributedString(markdown: text, options: options) else { return AttributedString(text) }
        for run in result.runs {
            if run.inlinePresentationIntent?.contains(.code) == true {
                result[run.range].font = .system(.callout, design: .monospaced)
                result[run.range].backgroundColor = Color.primary.opacity(0.07)
            }
            if run.link != nil {
                result[run.range].foregroundColor = Theme.light
                result[run.range].underlineStyle = .single
            }
        }
        return result
    }
}

/// Words are shown when they arrive. While more may follow, the caret stands behind the last one.
private struct Words: View {
    let text: AttributedString
    let isGrowing: Bool

    var body: some View {
        Text(isGrowing ? text + Self.caret : text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Two narrow spaces, and the second one is lit. The joiner keeps them on the line of the last word.
    private static let caret: AttributedString = {
        var light = AttributedString("\u{2009}")
        light.backgroundColor = Theme.light
        return AttributedString("\u{2060}\u{200A}\u{2060}") + light + AttributedString("\u{2060}")
    }()
}

private struct CodeBlock: View {
    let code: CodeText

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(code.language.isEmpty ? "Code" : code.language).font(.caption).foregroundStyle(.secondary)
                Spacer()
                CopyButton(text: { code.text }, label: "Copy code")
            }
            .padding(.leading, 14)
            ScrollView(.horizontal) {
                VStack(alignment: .leading, spacing: Self.spacing) {
                    ForEach(code.pieces) { Piece(piece: $0, language: code.language).equatable() }
                }
                .padding([.horizontal, .bottom], 14)
            }
            .scrollIndicators(.never)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.sheet, in: .rect(cornerRadius: Theme.panel, style: .continuous))
    }

    private static let spacing: CGFloat = 3

    private struct Piece: View, Equatable {
        let piece: CodeText.Piece
        let language: String
        @Environment(\.colorScheme) private var scheme

        nonisolated static func == (one: Self, other: Self) -> Bool { one.piece == other.piece && one.language == other.language }

        var body: some View {
            Text(coloured).font(.system(.footnote, design: .monospaced)).lineSpacing(spacing).textSelection(.enabled).fixedSize()
        }

        private var coloured: AttributedString {
            var result = AttributedString(piece.text)
            let text = result.utf8
            var position = text.startIndex, offset = 0
            for (range, style) in Highlighter.spans(in: piece.text, language: language, within: piece.within) {
                let start = text.index(position, offsetBy: range.lowerBound - offset), end = text.index(start, offsetBy: range.count)
                result[start..<end].foregroundColor = Theme.code(style, isDark: scheme == .dark)
                (position, offset) = (end, range.upperBound)
            }
            return result
        }
    }
}

private struct TableBlock: View {
    let header: [String]
    let rows: [[String]]

    var body: some View {
        ScrollView(.horizontal) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 22, verticalSpacing: 9) {
                GridRow { ForEach(header.indices, id: \.self) { Cell(text: header[$0]).equatable().fontWeight(.semibold) } }
                ForEach(rows.indices, id: \.self) { row in
                    Divider().gridCellUnsizedAxes(.horizontal)
                    GridRow { ForEach(rows[row].indices, id: \.self) { Cell(text: rows[row][$0]).equatable() } }
                }
            }
            .font(.subheadline)
            .textSelection(.enabled)
            .padding(14)
        }
        .scrollIndicators(.never)
        .background(Theme.sheet, in: .rect(cornerRadius: Theme.panel, style: .continuous))
    }

    /// Its marks are read once, and not again for every row that follows.
    private struct Cell: View, Equatable {
        let text: String
        var body: some View { Text(BlockView.inline(text)) }
    }
}

struct CopyButton: View {
    /// Only put together when it is asked for.
    let text: () -> String
    let label: String
    @State private var isDone = false

    var body: some View {
        Button {
            UIPasteboard.general.string = text()
            isDone = true
            Task { try? await Task.sleep(for: .seconds(1.4)); isDone = false }
        } label: {
            Image(systemName: isDone ? "checkmark" : "square.on.square")
                .font(.system(size: 14, weight: .medium))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 44, height: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .accessibilityLabel(isDone ? "Copied" : label)
    }
}
