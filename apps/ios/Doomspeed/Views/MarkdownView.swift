import DoomCore
import SwiftUI
import UIKit

struct MarkdownView: View {
    let stream: MarkdownStream
    let isGrowing: Bool

    var body: some View {
        let blocks = stream.blocks
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(blocks.enumerated()), id: \.element.id) { index, block in
                // Finished blocks compare equal and are skipped, so only the last one is laid out while text arrives.
                BlockView(content: block.content, isGrowing: isGrowing && block.id == blocks.last?.id)
                    .equatable()
                    .padding(.top, index == 0 ? 0 : Self.gap(blocks[index - 1].content, block.content))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Code and tables have no place for the caret, so it stands below them.
    static func endsInWords(_ stream: MarkdownStream) -> Bool {
        switch stream.blocks.last?.content { case .code, .table, .rule, nil: false; default: true }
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
            Passage(text: Self.inline(text), isGrowing: isGrowing).font(.body).lineSpacing(3)
        case .heading(let level, let text):
            Passage(text: Self.inline(text), isGrowing: isGrowing)
                .font((level == 1 ? Font.title2 : level == 2 ? .title3 : .headline).weight(.semibold))
                .accessibilityAddTraits(.isHeader)
        case .code(let language, let code):
            CodeBlock(language: language, code: code)
        case .item(let marker, let depth, let text):
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                Text(marker).foregroundStyle(.secondary).monospacedDigit().frame(minWidth: 14, alignment: .trailing)
                Passage(text: Self.inline(text), isGrowing: isGrowing).lineSpacing(3)
            }
            .font(.body)
            .padding(.leading, CGFloat(depth) * 22)
        case .task(let isDone, let depth, let text):
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                Image(systemName: isDone ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isDone ? AnyShapeStyle(Theme.good) : AnyShapeStyle(.secondary))
                    .accessibilityLabel(isDone ? "Done" : "Not done")
                Passage(text: Self.inline(text), isGrowing: isGrowing).lineSpacing(3)
            }
            .font(.body)
            .padding(.leading, CGFloat(depth) * 22)
        case .quote(let text):
            Passage(text: Self.inline(text), isGrowing: isGrowing)
                .font(.body).lineSpacing(3).foregroundStyle(.secondary)
                .padding(.leading, 14)
                .overlay(alignment: .leading) { Rectangle().fill(Theme.hairline).frame(width: 2) }
        case .table(let header, let rows): TableBlock(header: header, rows: rows)
        case .rule: Divider().padding(.vertical, 6)
        }
    }

    static func inline(_ text: String) -> AttributedString {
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
private struct Passage: View {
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

struct CodeBlock: View {
    let language: String
    let code: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language.isEmpty ? "Code" : language).font(.caption).foregroundStyle(.secondary)
                Spacer()
                CopyButton(text: code, label: "Copy code")
            }
            .padding(.leading, 14)
            ScrollView(.horizontal) {
                Text(Self.coloured(code, language: language))
                    .font(.system(.footnote, design: .monospaced))
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .fixedSize()
                    .padding([.horizontal, .bottom], 14)
            }
            .scrollIndicators(.never)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.sheet, in: .rect(cornerRadius: Theme.panel, style: .continuous))
    }

    static func coloured(_ code: String, language: String) -> AttributedString {
        var result = AttributedString(code)
        let text = code.utf8
        var position = text.startIndex, offset = 0
        var place = result.startIndex
        // The spans are in order, so the two texts are walked once, side by side.
        for (range, style) in Highlighter.spans(in: code, language: language) {
            let start = text.index(position, offsetBy: range.lowerBound - offset), end = text.index(start, offsetBy: range.count)
            let from = result.characters.index(place, offsetBy: code.distance(from: position, to: start))
            let to = result.characters.index(from, offsetBy: code.distance(from: start, to: end))
            result[from..<to].foregroundColor = Theme.code(style)
            (position, offset, place) = (end, range.upperBound, to)
        }
        return result
    }
}

private struct TableBlock: View {
    let header: [String]
    let rows: [[String]]

    var body: some View {
        ScrollView(.horizontal) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 22, verticalSpacing: 9) {
                GridRow { ForEach(header.indices, id: \.self) { Text(BlockView.inline(header[$0])).fontWeight(.semibold) } }
                ForEach(rows.indices, id: \.self) { row in
                    Divider().gridCellUnsizedAxes(.horizontal)
                    GridRow { ForEach(rows[row].indices, id: \.self) { Text(BlockView.inline(rows[row][$0])) } }
                }
            }
            .font(.subheadline)
            .textSelection(.enabled)
            .padding(14)
        }
        .scrollIndicators(.never)
        .background(Theme.sheet, in: .rect(cornerRadius: Theme.panel, style: .continuous))
    }
}

struct CopyButton: View {
    let text: String
    let label: String
    @State private var isDone = false

    var body: some View {
        Button {
            UIPasteboard.general.string = text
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
