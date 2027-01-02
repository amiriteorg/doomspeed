import DoomCore
import SwiftUI

/// A question and its answer, row by row. An answer to the question being typed uses the same view, so it doesn't move when it
/// is sent.
struct EntryView: View {
    /// Nil while the question is still being typed.
    let turn: TurnModel?
    let draft: Instant?
    /// The row to begin with. What is above it isn't built.
    let start: Row.ID?
    let isFirst, isLast: Bool
    let thread: ThreadModel

    var body: some View {
        let all = turn?.turn.rows(isLast: isLast) ?? [], rows = all[(all.firstIndex { $0.id == start } ?? 0)...]
        if let turn, case .prompt? = rows.first?.content { Command(text: turn.turn.prompt).padding(.top, isFirst ? 0 : 40) }
        if let instant = turn?.turn.instant ?? draft { InstantCard(instant: instant).padding(.top, turn != nil ? 12 : isFirst ? 0 : 40) }
        if let turn, !turn.isInstant {
            ForEach(rows) { row in RowView(row: row, turn: turn.turn, last: rows.last { !$0.isBelow }, thread: thread) }
        }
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

private extension Row {
    /// Whether it stands below the answer and isn't a part of it.
    var isBelow: Bool { switch content { case .waiting, .ending: true; default: false } }
}

private struct RowView: View {
    let row: Row
    let turn: Turn
    /// The last row of the answer. It grows while the run goes on.
    let last: Row?
    let thread: ThreadModel

    private static let gap: CGFloat = 14

    var body: some View {
        let isGrowing = !turn.status.isOver && row.id == last?.id
        switch row.content {
        case .prompt: EmptyView()
        case .plan(let steps): PlanView(steps: steps).padding(.top, Self.gap)
        case .words(let blocks, let above): Passage(blocks: blocks, above: above, gap: Self.gap, isGrowing: isGrowing).equatable()
        case .thought(let text): ThoughtView(text: text).padding(.top, Self.gap)
        case .tools(let calls): ToolGroup(calls: calls, isLast: isGrowing).padding(.top, Self.gap)
        case .notice(let text): Text(text).font(.subheadline).foregroundStyle(.secondary).selectable().padding(.top, Self.gap)
        case .decision(let title, let subject, let choice): DecisionView(title: title, subject: subject, choice: choice).padding(.top, Self.gap)
        case .waiting: RunLine(thread: thread, turn: turn, hasCaret: hasCaret).padding(.top, Self.gap)
        case .ending: Ending(turn: turn, isLast: turn.id == thread.turns.last?.id, thread: thread).padding(.top, Self.gap)
        }
    }

    private var hasCaret: Bool { if case .words(let blocks, _)? = last?.content { Passage.endsInWords(blocks) } else { false } }
}

private struct Ending: View {
    let turn: Turn
    let isLast: Bool
    let thread: ThreadModel

    @Environment(AppModel.self) private var app

    var body: some View { VStack(alignment: .leading, spacing: 14) { ending } }

    @ViewBuilder private var ending: some View {
        switch turn.status {
        case .failed(let reason):
            VStack(alignment: .leading, spacing: 10) {
                Label { Text(reason).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "exclamationmark.triangle").foregroundStyle(Theme.bad) }
                    .font(.subheadline)
                    .textSelection(.enabled)
                if isLast {
                    HStack {
                        again("Try again")
                        // Trying alone won't help an agent that nobody has signed in to.
                        if reason == thread.agentProblem { Button("Open Settings") { app.sheet = .settings }.buttonStyle(.glass).font(.subheadline.weight(.semibold)) }
                    }
                }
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
    @State private var isWhole = false

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(choice).fontWeight(.medium)
                Text(subject.isEmpty ? title : subject).font(.system(.footnote, design: subject.isEmpty ? .default : .monospaced)).lineLimit(isWhole ? nil : 3)
            }
        } icon: { Image(systemName: "hand.raised") }
        .contentShape(.rect)
        .onTapGesture { isWhole.toggle() }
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
