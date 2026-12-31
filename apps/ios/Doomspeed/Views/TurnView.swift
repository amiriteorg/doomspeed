import DoomCore
import SwiftUI

/// A row of the thread. The list only looks at the innermost id, and leaves out a row whose id it has seen already. So an id
/// names the turn as well, and not only the place in it.
struct RowID: Hashable {
    let turn: String
    let part: Int
    var block = 0
}

/// A question and its answer. An answer to the question being typed uses the same view, so it doesn't move when it is sent.
struct EntryView: View {
    /// Nil while the question is still being typed.
    let turn: TurnModel?
    let draft: Instant?
    let isFirst, isLast: Bool
    let thread: ThreadModel

    var body: some View {
        if let turn { Command(text: turn.turn.prompt).padding(.top, isFirst ? 0 : 40) }
        if let instant = turn?.turn.instant ?? draft { InstantCard(instant: instant).padding(.top, turn != nil ? 12 : isFirst ? 0 : 40) }
        if let turn, !turn.isInstant { AnswerView(turn: turn.turn, isLast: isLast, thread: thread) }
    }
}

/// What the person said. It stands above its answer like the head of a chapter.
private struct Command: View {
    let text: String

    var body: some View {
        Text(text)
            .font(text.count > 160 ? .body.weight(.medium) : Font(UIFont.preferredFont(forTextStyle: Theme.command)))
            .contextMenu { Button("Copy", systemImage: "square.on.square") { UIPasteboard.general.string = text } }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel("You: \(text)")
            .accessibilityAddTraits(.isHeader)
    }
}

private struct AnswerView: View {
    let turn: Turn
    let isLast: Bool
    let thread: ThreadModel

    @Environment(AppModel.self) private var app

    /// Tools that ran right after each other are one group.
    private struct Item: Identifiable {
        enum Content { case text(MarkdownStream), thought(String), tools([ToolCall]), notice(String), decision(title: String, subject: String, choice: String) }
        let id: RowID
        var content: Content
    }

    private var items: [Item] {
        var items: [Item] = []
        for (index, part) in turn.parts.enumerated() {
            let id = RowID(turn: turn.id, part: index)
            switch part {
            case .text(let text): items.append(Item(id: id, content: .text(text)))
            case .thought(let text): items.append(Item(id: id, content: .thought(text)))
            case .notice(let text): items.append(Item(id: id, content: .notice(text)))
            case .decision(let title, let subject, let choice, let role):
                // What was approved once is in the line of the step itself.
                if role != .allow { items.append(Item(id: id, content: .decision(title: title, subject: subject, choice: choice))) }
            case .tool(let call):
                if case .tools(let calls)? = items.last?.content { items[items.count - 1].content = .tools(calls + [call]) } else { items.append(Item(id: id, content: .tools([call]))) }
            }
        }
        return items
    }

    var body: some View {
        let items = items, isRunning = !turn.status.isOver
        if !turn.plan.isEmpty { PlanView(steps: turn.plan).padding(.top, Self.gap) }
        ForEach(items) { item in
            let isGrowing = isRunning && item.id == items.last?.id
            switch item.content {
            case .text(let text): MarkdownView(id: item.id, stream: text, isGrowing: isGrowing, above: Self.gap)
            case .thought(let text): ThoughtView(text: text).padding(.top, Self.gap)
            case .tools(let calls): ToolGroup(calls: calls, isLast: isGrowing).padding(.top, Self.gap)
            case .notice(let text): Text(text).font(.subheadline).foregroundStyle(.secondary).textSelection(.enabled).padding(.top, Self.gap)
            case .decision(let title, let subject, let choice): DecisionView(title: title, subject: subject, choice: choice).padding(.top, Self.gap)
            }
        }
        if isLast { RunLine(thread: thread, turn: turn, hasCaret: hasCaret(items.last)).padding(.top, Self.gap) }
        if !isRunning { VStack(alignment: .leading, spacing: Self.gap) { ending }.padding(.top, Self.gap) }
    }

    private static let gap: CGFloat = 14

    private func hasCaret(_ item: Item?) -> Bool {
        if case .text(let text)? = item?.content { MarkdownView.endsInWords(text) } else { false }
    }

    @ViewBuilder private var ending: some View {
        switch turn.status {
        case .failed(let reason):
            VStack(alignment: .leading, spacing: 10) {
                Label { Text(reason).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "exclamationmark.triangle").foregroundStyle(Theme.bad) }
                    .font(.subheadline)
                    .textSelection(.enabled)
                if isLast { again("Try again") }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.sheet, in: .rect(cornerRadius: Theme.panel, style: .continuous))
        case .unknown:
            VStack(alignment: .leading, spacing: 10) {
                Label("Result unknown. The app was closed before the end arrived.", systemImage: "questionmark.circle").font(.subheadline).foregroundStyle(.secondary)
                if isLast { again("Ask again") }
            }
        case .stopped: Label("Cancelled", systemImage: "stop.circle").font(.subheadline).foregroundStyle(.secondary)
        default: EmptyView()
        }
        HStack(spacing: 0) {
            Button { app.sheet = .run(turn.id) } label: {
                Text(turn.source).font(.footnote).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).frame(minHeight: 44).contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Shows the details of this run")
            Spacer(minLength: 8)
            if !turn.answer.isEmpty { CopyButton(text: { turn.answer }, label: "Copy answer").padding(.trailing, -12) }
        }
        .padding(.vertical, -8)
    }

    /// This starts a second run, so it is never done without a tap.
    private func again(_ title: String) -> some View {
        Button(title) { thread.sendAgain() }.buttonStyle(.glass).font(.subheadline.weight(.semibold)).disabled(thread.isRunning)
    }
}

private struct ThoughtView: View {
    let text: String
    @State private var isOpen = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { withAnimation(Theme.quick) { isOpen.toggle() } } label: {
                HStack(spacing: 8) {
                    Text("Reasoning")
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).rotationEffect(.degrees(isOpen ? 90 : 0))
                }
                .font(.subheadline).foregroundStyle(.secondary).frame(minHeight: 32).contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityValue(isOpen ? "Open" : "Closed")
            if isOpen { Text(text).textSelection(.enabled).font(.subheadline).lineSpacing(3).foregroundStyle(.secondary) }
        }
    }
}

struct DecisionView: View {
    let title: String, subject: String, choice: String

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(choice).fontWeight(.medium)
                Text(subject.isEmpty ? title : subject).font(.system(.footnote, design: subject.isEmpty ? .default : .monospaced)).lineLimit(3)
            }
        } icon: { Image(systemName: "hand.raised") }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
    }
}

private struct PlanView: View {
    let steps: [PlanStep]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(steps.indices, id: \.self) { index in
                let step = steps[index]
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: step.status == .done ? "checkmark.circle.fill" : step.status == .active ? "circle.dotted.circle" : "circle")
                        .foregroundStyle(step.status == .active ? AnyShapeStyle(Theme.light) : AnyShapeStyle(.secondary))
                        .accessibilityLabel(step.status == .done ? "Done" : step.status == .active ? "In progress" : "To do")
                    Text(step.text).foregroundStyle(step.status == .done ? .secondary : .primary).fontWeight(step.status == .active ? .medium : .regular)
                }
            }
        }
        .font(.subheadline)
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.sheet, in: .rect(cornerRadius: Theme.panel, style: .continuous))
    }
}

/// What can't be seen from the answer itself: what is waited for and how long already, and what is wrong. It says nothing
/// while words arrive, or when all is done.
private struct RunLine: View {
    let thread: ThreadModel
    let turn: Turn
    /// The caret stands behind the last word already.
    let hasCaret: Bool

    @Environment(AppModel.self) private var app

    var body: some View {
        if let problem = problem(turn) {
            VStack(alignment: .leading, spacing: 1) {
                Text(problem).foregroundStyle(Theme.bad)
                if thread.route != nil { Button("Reconnect") { thread.reconnect() }.fontWeight(.semibold).frame(minHeight: 44) }
            }
            .font(.subheadline)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("run")
        } else if !turn.status.isOver, turn.approvals.isEmpty {
            TimelineView(.periodic(from: turn.sent, by: 1)) { time in
                let quiet = Int(time.date.timeIntervalSince(turn.first == nil ? turn.sent : thread.heard))
                // The next word comes here.
                let text = waits(turn, quiet)
                if text != nil || !hasCaret {
                    HStack(spacing: 10) {
                        if !hasCaret { Rectangle().fill(Theme.light).frame(width: Theme.caret, height: 22) }
                        if let text { Text(text).font(.subheadline).foregroundStyle(.secondary).monospacedDigit() }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(text ?? "Streaming")
                }
            }
            .accessibilityIdentifier("run")
        }
    }

    private func problem(_ turn: Turn) -> String? {
        switch thread.line {
        case .refused(let problem): turn.status.isOver ? problem.message : "\(problem.message) Run status unknown."
        case .lost where !turn.status.isOver: "Connection lost. Run status unknown."
        case .live(workerIsOnline: false) where !turn.status.isOver: "Host offline. Run status unknown."
        default: nil
        }
    }

    private func waits(_ turn: Turn, _ quiet: Int) -> String? {
        if thread.isStopping { return "Stopping" }
        if turn.first == nil {
            var text = "Waiting for first output"
            if case .agent(let agent)? = thread.route, !thread.agentIsReady { text = "Starting \(app.connections.agent(agent)?.name ?? agent.agent)" }
            return quiet < 2 ? text : "\(text), \(quiet) s"
        }
        return quiet < 10 ? nil : "Nothing new for \(quiet) s"
    }
}
