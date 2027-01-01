import DoomCore
import SwiftUI
import UIKit

/// A few blocks of a text. A finished one answers for all of them at once.
struct Passage: View, Equatable {
    let blocks: ArraySlice<MarkdownBlock>
    /// The block in front of the first one, and the distance if there is none.
    let above: MarkdownBlock.Content?
    let gap: CGFloat
    let isGrowing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(blocks.indices, id: \.self) { index in
                // Finished blocks compare equal and are skipped, so only the last one is laid out while text arrives.
                BlockView(content: blocks[index].content, isGrowing: isGrowing && index == blocks.indices.last)
                    .equatable()
                    .padding(.top, (index == blocks.startIndex ? above : blocks[index - 1].content).map { Self.gap($0, blocks[index].content) } ?? gap)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Code and tables have no place for the caret, so it stands below them.
    static func endsInWords(_ blocks: ArraySlice<MarkdownBlock>) -> Bool {
        switch blocks.last?.content { case .code, .table, .rule, nil: false; default: true }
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
        case .code(let code): CodeBlock(code: code, isGrowing: isGrowing)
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
        case .table(let header, let rows): TableBlock(header: header, rows: rows, isGrowing: isGrowing)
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
        Text(isGrowing ? text + Self.caret : text).selectable(!isGrowing).frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Two narrow spaces, and the second one is lit. The joiner keeps them on the line of the last word.
    private static let caret: AttributedString = {
        var light = AttributedString("\u{2009}")
        light.backgroundColor = Theme.light
        return AttributedString("\u{2060}\u{200A}\u{2060}") + light + AttributedString("\u{2060}")
    }()
}

/// What lets people select words costs the system more than the words themselves. So it comes when the thread is at rest: not
/// while one opens, scrolls or grows.
private struct Selectable: ViewModifier {
    let isFinal: Bool
    @Environment(\.isAtRest) private var isAtRest
    @State private var isOn = false

    func body(content: Content) -> some View {
        if isOn { content.textSelection(.enabled) } else { content.onChange(of: isFinal && isAtRest, initial: true) { _, isDue in if isDue { isOn = true } } }
    }
}

extension View {
    func selectable(_ isFinal: Bool = true) -> some View { modifier(Selectable(isFinal: isFinal)) }
}

extension EnvironmentValues {
    /// Whether nothing on the screen has moved for a moment.
    @Entry var isAtRest = true
}

/// Goes on a scroll view, and tells what is in it whether it is at rest.
struct Rests: ViewModifier {
    @State private var isMoving = false
    @State private var isAtRest = false

    func body(content: Content) -> some View {
        content
            .environment(\.isAtRest, isAtRest)
            .onScrollPhaseChange { _, phase in isMoving = phase.isScrolling }
            .task(id: isMoving) {
                isAtRest = false
                if !isMoving, (try? await Task.sleep(for: .milliseconds(300))) != nil { isAtRest = true }
            }
    }
}

private struct CodeBlock: View {
    let code: CodeText
    let isGrowing: Bool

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
                    ForEach(code.pieces) { Piece(piece: $0, language: code.language, isGrowing: isGrowing && $0.id == code.pieces.last?.id).equatable() }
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
        let isGrowing: Bool
        @Environment(\.colorScheme) private var scheme

        nonisolated static func == (one: Self, other: Self) -> Bool { one.piece == other.piece && one.language == other.language && one.isGrowing == other.isGrowing }

        var body: some View {
            Text(coloured).font(.system(.footnote, design: .monospaced)).lineSpacing(spacing).selectable(!isGrowing).fixedSize()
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

/// Each column is one text for several rows, and all lines are equally high. A view for each cell took longer to lay out than
/// everything else on the screen.
private struct TableBlock: View {
    let header: [String]
    let rows: [[String]]
    let isGrowing: Bool
    @Environment(\.dynamicTypeSize) private var size

    /// Only the last piece is laid out again while rows arrive.
    private static let piece = 12

    var body: some View {
        let font = UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(size)))
        let height = (font.lineHeight + 19).rounded(.up)
        ScrollView(.horizontal) {
            Grid(alignment: .topLeading, horizontalSpacing: 22, verticalSpacing: 0) {
                GridRow { ForEach(header.indices, id: \.self) { Column(cells: [header[$0]], isGrowing: false).equatable().fontWeight(.semibold) } }
                ForEach(Array(stride(from: 0, to: rows.count, by: Self.piece)), id: \.self) { start in
                    let end = min(start + Self.piece, rows.count)
                    GridRow {
                        ForEach(header.indices, id: \.self) { column in
                            Column(cells: rows[start..<end].map { $0[column] }, isGrowing: isGrowing && end == rows.count).equatable()
                        }
                    }
                }
            }
            .font(.subheadline)
            .lineHeight(.exact(points: height))
            .background { Lines(height: height).fill(Theme.hairline) }
            .padding(.horizontal, 14)
            .padding(.vertical, 5)
        }
        .scrollIndicators(.never)
        .background(Theme.sheet, in: .rect(cornerRadius: Theme.panel, style: .continuous))
        // To somebody who listens, a table is its rows.
        .accessibilityRepresentation {
            VStack { ForEach(rows.indices, id: \.self) { row in Text(zip(header, rows[row]).map { "\($0): \($1)" }.joined(separator: ", ")) } }
        }
    }

    private struct Column: View, Equatable {
        let cells: [String]
        let isGrowing: Bool

        var body: some View {
            Text(cells.enumerated().reduce(into: AttributedString()) { text, cell in
                if cell.offset > 0 { text += AttributedString("\n") }
                // An empty line at the end wouldn't count.
                text += cell.element.isEmpty ? AttributedString(" ") : BlockView.inline(cell.element)
            })
            .fixedSize()
            .selectable(!isGrowing)
        }
    }

    /// One between every two rows.
    private nonisolated struct Lines: Shape {
        let height: CGFloat

        func path(in rect: CGRect) -> Path {
            Path { path in for y in stride(from: height, to: rect.height - 1, by: height) { path.addRect(CGRect(x: 0, y: y, width: rect.width, height: 0.5)) } }
        }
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
