import DoomCore
import SwiftUI

/// What an agent did between two passages of text.
struct ToolGroup: View {
    let calls: [ToolCall]
    let isLast: Bool

    @State private var isOpen = false

    var body: some View {
        // What is done goes quiet. The newest one stays in view while the agent works.
        let collapses = calls.count > 3, done = isLast ? Array(calls.dropLast()) : calls
        VStack(alignment: .leading, spacing: 2) {
            if collapses {
                Button { withAnimation(Theme.quick) { isOpen.toggle() } } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .rotationEffect(.degrees(isOpen ? 90 : 0))
                            .frame(width: 18)
                        Text(Self.summary(done))
                    }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(minHeight: 44)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
            ForEach(!collapses || isOpen ? calls : Array(calls.suffix(isLast ? 1 : 0))) { ToolRow(call: $0) }
        }
    }

    static func summary(_ calls: [ToolCall]) -> String {
        func count(_ kinds: Set<ToolCall.Kind>) -> Int { calls.count { kinds.contains($0.kind) } }
        func phrase(_ number: Int, _ one: String, _ many: String) -> String? { number == 0 ? nil : number == 1 ? one : "\(number) \(many)" }
        let files = Set(calls.filter { $0.kind == .edit }.flatMap { $0.changes.isEmpty ? [$0.title] : $0.changes.map(\.path) }).count
        let parts = [
            phrase(files, "changed a file", "files changed"), phrase(count([.run]), "1 command", "commands"),
            phrase(count([.read]), "1 file read", "files read"), phrase(count([.search]), "1 search", "searches"),
            phrase(count([.web]), "1 page", "pages"), phrase(count([.agent]), "1 helper", "helpers"), phrase(count([.other]), "1 other step", "other steps"),
        ].compactMap(\.self)
        let text = parts.joined(separator: ", ")
        return text.prefix(1).uppercased() + text.dropFirst()
    }
}

struct ToolRow: View {
    let call: ToolCall
    @State private var isOpen = false

    var body: some View {
        let hasMore = !call.output.isEmpty || !call.changes.isEmpty
        VStack(alignment: .leading, spacing: 6) {
            Button { withAnimation(Theme.quick) { isOpen.toggle() } } label: {
                HStack(spacing: 10) {
                    Image(systemName: call.status == .failed ? "exclamationmark.circle" : call.kind.symbol)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(call.status == .failed ? AnyShapeStyle(Theme.bad) : AnyShapeStyle(.secondary))
                        .frame(width: 18)
                    Text(call.title.isEmpty ? call.kind.name : call.shortTitle)
                        .font(.system(.footnote, design: call.title.isEmpty ? .default : .monospaced))
                        .lineLimit(1)
                        .truncationMode(call.kind == .run ? .tail : .middle)
                        .foregroundStyle(call.status == .running ? .primary : .secondary)
                    if !call.changes.isEmpty {
                        let added = call.changes.reduce(0) { $0 + $1.added }, removed = call.changes.reduce(0) { $0 + $1.removed }
                        Text("\(Text("+\(added)").foregroundStyle(Theme.good)) \(Text("−\(removed)").foregroundStyle(Theme.bad))")
                    }
                    Spacer(minLength: 0)
                    if hasMore {
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(isOpen ? 90 : 0))
                    }
                }
                .font(.system(.caption, design: .monospaced))
                .frame(minHeight: 36)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(!hasMore)
            .accessibilityLabel("\(call.kind.name) \(call.title), \(call.status.name)")

            if isOpen, hasMore { ToolDetail(call: call).padding(.leading, 28).padding(.bottom, 6) }
        }
    }
}

private struct ToolDetail: View {
    let call: ToolCall

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(call.changes.indices, id: \.self) { DiffView(change: call.changes[$0], showsPath: call.changes.count > 1) }
            if !call.output.isEmpty {
                ScrollView([.vertical, .horizontal]) {
                    Text(call.output.count > 20_000 ? "…" + call.output.suffix(20_000) : call.output)
                        .font(.system(.caption, design: .monospaced))
                        .lineSpacing(3)
                        .textSelection(.enabled)
                        .fixedSize()
                        .padding(12)
                }
                .defaultScrollAnchor(.topLeading)
                .frame(maxWidth: .infinity, maxHeight: 260, alignment: .topLeading)
                .fixedSize(horizontal: false, vertical: true)
                .background(Theme.sheet, in: .rect(cornerRadius: Theme.panel, style: .continuous))
            }
        }
    }
}

struct DiffView: View {
    let change: FileChange
    var showsPath = true
    /// Somebody decides about it, so nothing of the path is left out.
    var isAsked = false
    /// All at once would keep the screen waiting when a file is long.
    @State private var limit = 400

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if showsPath {
                Text(change.path)
                    .foregroundStyle(isAsked ? .primary : .secondary).lineLimit(isAsked ? nil : 1).truncationMode(.middle).fixedSize(horizontal: false, vertical: isAsked).padding(.horizontal, 12).padding(.bottom, 6)
            }
            ScrollView(.horizontal) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(change.lines.prefix(limit).enumerated()), id: \.offset) { _, line in
                        Text((line.kind == .added ? "+ " : line.kind == .removed ? "− " : "  ") + (line.text.isEmpty ? " " : line.text))
                            .fixedSize()
                            .padding(.horizontal, 12).padding(.vertical, 1.5)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .foregroundStyle(line.kind == .same ? .secondary : .primary)
                            .background(line.kind == .added ? Theme.addedLine : line.kind == .removed ? Theme.removedLine : .clear, in: .rect)
                    }
                }
                .containerRelativeFrame(.horizontal, alignment: .leading) { length, _ in length }
                .fixedSize(horizontal: true, vertical: false)
            }
            .scrollIndicators(.never)
            .textSelection(.enabled)
            if change.lines.count > limit {
                Button("Show \(min(change.lines.count - limit, limit)) of \(change.lines.count - limit) more lines") { limit *= 2 }
                    .fontWeight(.semibold).padding(.horizontal, 12).frame(minHeight: 44)
            }
        }
        .font(.system(.caption, design: .monospaced))
        .padding(.vertical, 10)
        .background(Theme.sheet, in: .rect(cornerRadius: Theme.panel, style: .continuous))
    }
}

extension ToolCall {
    var shortTitle: String {
        title.split(separator: "\n").first.map(String.init) ?? title
    }
}

extension ToolCall.Status {
    var name: String { switch self { case .running: "running"; case .done: "done"; case .failed: "failed" } }
}

extension ToolCall.Kind {
    var symbol: String {
        switch self {
        case .run: "terminal"
        case .read: "doc.text"
        case .edit: "pencil"
        case .search: "magnifyingglass"
        case .web: "globe"
        case .agent: "person.2"
        case .other: "wrench.adjustable"
        }
    }

    var name: String {
        switch self {
        case .run: "Command"
        case .read: "Read"
        case .edit: "Edit"
        case .search: "Search"
        case .web: "Web"
        case .agent: "Helper"
        case .other: "Tool"
        }
    }

    /// For the line next to the ring: "Running swift test".
    var activity: String {
        switch self {
        case .run: "Running"
        case .read: "Reading"
        case .edit: "Editing"
        case .search: "Searching"
        case .web: "Looking up"
        case .agent: "Working with a helper on"
        case .other: "Using"
        }
    }
}
