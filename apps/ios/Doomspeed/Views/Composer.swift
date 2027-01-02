import DoomCore
import SwiftUI

/// Everything made of glass at the bottom of the screen. It is one container, so the pieces melt into each other.
struct Composer: View {
    let thread: ThreadModel

    @Environment(AppModel.self) private var app
    @Namespace private var glass
    @State private var isFocused = false
    @State private var sent = 0
    private var host: Host? { if case .agent(let route) = thread.route { app.connections.host(route.host) } else { nil } }

    var body: some View {
        GlassEffectContainer(spacing: 12) {
            VStack(alignment: .leading, spacing: 10) {
                if let request = thread.approvals.first {
                    ApprovalPanel(request: request, count: thread.approvals.count, host: host, isDeciding: thread.deciding.contains(request.id)) { thread.answer(request, with: $0, secret: $1) }
                        .id(request.id)
                        .glassEffect(.regular, in: .rect(cornerRadius: Theme.glass, style: .continuous))
                        .glassEffectID("request", in: glass)
                } else if let problem = thread.agentProblem, thread.hasWords, !thread.keepsInstant, thread.turns.last?.turn.status != .failed(problem) {
                    // It is said once, and only while there are words for the agent.
                    AgentProblem(text: problem, thread: thread)
                }
                if !thread.queue.isEmpty { queue }
                if app.connections.provider(Provider.chatGPT.id) != nil, case .model(Provider.chatGPT.id, _)? = thread.route { plan }
                field
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .sensoryFeedback(.impact(weight: .light), trigger: sent)
        .sensoryFeedback(.warning, trigger: thread.approvals.first?.id) { $1 != nil }
        .onChange(of: thread.id, initial: true) {
            isFocused = isForWriting
            Launch.isReady(app.workspace.measurements)
        }
        .onChange(of: app.sheet) { isFocused = app.sheet == nil && isForWriting }
    }

    // MARK: The field

    /// An old thread is opened to read it, and before anything is connected there is nobody to write to.
    private var isForWriting: Bool { thread.hasDraft || thread.isEmpty && !app.connections.isEmpty }

    private var placeholder: String {
        if thread.isRunning { return "Add the next command" }
        return "Say the word"
    }

    /// It is one and the same field before and after the first command. Two would lose the keyboard in between.
    private var field: some View {
        words
            .frame(minHeight: 52)
            .padding(.leading, thread.isEmpty ? 2 : 20)
            .padding(.trailing, thread.isEmpty ? 0 : 4)
            .glassEffect(thread.isEmpty ? .identity : .regular.interactive(), in: .rect(cornerRadius: Theme.glass, style: .continuous))
            .glassEffectID("field", in: glass)
    }

    private var words: some View {
        HStack(alignment: .bottom, spacing: 6) {
            ZStack(alignment: .topLeading) {
                if !thread.hasDraft {
                    Text(placeholder).font(Font(UIFont.preferredFont(forTextStyle: thread.isEmpty ? Theme.command : .body))).foregroundStyle(.secondary).lineLimit(1).padding(.leading, Theme.caret + 3).allowsHitTesting(false).accessibilityHidden(true)
                }
                PromptEditor(thread: thread, given: thread.given, isFocused: $isFocused, isLarge: thread.isEmpty) { submit() }
            }
            .padding(.vertical, 15)
            .contentShape(.rect)
            .onTapGesture { isFocused = true }
            HStack(spacing: 0) {
                if thread.isRunning { stopButton }
                if thread.hasWords { sendButton }
            }
            .padding(.vertical, 4)
        }
    }

    @ViewBuilder private var sendButton: some View {
        let label = Image(systemName: "arrow.up")
            .font(.system(size: 17, weight: .bold))
            .foregroundStyle(Theme.paper)
            .frame(width: 36, height: 36)
            .background(Theme.ink, in: .circle)
            .frame(width: 44, height: 44)
            .contentShape(.circle)
        if thread.keepsInstant, let route = thread.route {
            // The answer is already there. Whoever wants a model's word on it holds the button.
            Menu { Button("Ask \(app.workspace.label(of: route, session: thread.session).name)", systemImage: "arrow.up.forward") { submit(.model) } } label: { label } primaryAction: { submit() }
                .accessibilityLabel("Keep this answer")
                .accessibilityIdentifier("send")
        } else {
            Button { submit() } label: { label }
                .buttonStyle(.plain)
                .accessibilityLabel(thread.isRunning ? "Send when the run is over" : "Send")
                .accessibilityIdentifier("send")
        }
    }

    private var stopButton: some View {
        Button {
            NextFrame.after { app.workspace.measurements.record(.stop, $0) }
            thread.stop()
        } label: {
            Image(systemName: "stop.fill")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(thread.isStopping ? .tertiary : .primary)
                .frame(width: 36, height: 36)
                .background(.fill.tertiary, in: .circle)
                .frame(width: 44, height: 44)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .disabled(thread.isStopping)
        .accessibilityLabel("Stop")
        .accessibilityIdentifier("stop")
    }

    private func submit(_ way: ThreadModel.Way = .best) {
        guard thread.hasWords else { return }
        guard thread.keepsInstant || !app.workspace.isMissing(thread.route) else {
            // The words stay where they are until there is someone to send them to.
            app.sheet = .route
            return
        }
        NextFrame.after { app.workspace.measurements.record(.prompt, $0) }
        // A long answer needs the room that the keyboard takes. One that is already on its card doesn't.
        if way == .model || !thread.keepsInstant { isFocused = false }
        thread.submit(way)
        sent += 1
    }

    // MARK: Around it

    private var queue: some View {
        VStack(alignment: .trailing, spacing: 6) {
            ForEach(Array(thread.queue.enumerated()), id: \.offset) { index, text in
                HStack(spacing: 4) {
                    Text("Next").foregroundStyle(.secondary)
                    Text(text).lineLimit(1)
                    Button { thread.removeFromQueue(at: index) } label: { Image(systemName: "xmark").font(.caption.weight(.bold)).frame(width: 44, height: 44).contentShape(.rect) }
                        .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Remove from queue")
                }
                .font(.subheadline)
                .padding(.leading, 14)
                .glassEffect(.regular, in: .capsule)
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    /// OpenAI asks for both wherever somebody's plan pays.
    private var plan: some View {
        HStack(spacing: 6) {
            Text("Using ChatGPT plan").foregroundStyle(.secondary)
            Link("Manage usage", destination: ChatGPT.usagePage).fontWeight(.medium)
        }
        .font(.footnote)
        .padding(.leading, 20)
    }
}

/// The agent couldn't start. It says why itself, and often the reason is that nobody signed in to it yet.
private struct AgentProblem: View {
    let text: String
    let thread: ThreadModel
    @Environment(AppModel.self) private var app

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label { Text(text).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "exclamationmark.triangle").foregroundStyle(Theme.bad) }
            Button("Open Settings") { app.sheet = .settings }.fontWeight(.semibold).frame(minHeight: 32)
        }
        .font(.subheadline)
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: Theme.glass, style: .continuous))
    }
}

/// What the agent wants to do, exactly, and the ways to answer. It can't be confirmed by accident with the return key.
private struct ApprovalPanel: View {
    let request: Approval
    let count: Int
    let host: Host?
    let isDeciding: Bool
    let decide: (Approval.Option, _ secret: String?) -> Void
    /// Gone with this panel. It is never part of the thread.
    @State private var secret = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text(request.title).font(.headline).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if count > 1 { Text("1 of \(count)").font(.footnote).foregroundStyle(.secondary) }
            }
            if let needed = request.secret { self.needed(needed) } else if !request.subject.isEmpty || !request.changes.isEmpty {
                ViewThatFits(in: .vertical) {
                    details
                    ScrollView { details }.scrollIndicatorsFlash(onAppear: true).frame(maxHeight: 260)
                }
                .frame(maxHeight: 260)
                .fixedSize(horizontal: false, vertical: true)
            }
            if request.secret != nil { saving } else if request.isPermission { permission } else { choices }
        }
        .padding(16)
        .disabled(isDeciding)
        .opacity(isDeciding ? 0.6 : 1)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("approval")
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 8) {
            // One file that changes says its own name.
            let isNamed = request.changes.count == 1 && request.changes[0].path == request.subject
            if !request.subject.isEmpty, !isNamed {
                Text(request.subject)
                    .font(.system(.footnote, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.sheet, in: .rect(cornerRadius: Theme.panel, style: .continuous))
            }
            ForEach(request.changes.indices, id: \.self) { DiffView(change: request.changes[$0], isAsked: true) }
        }
    }

    /// Where it goes is what the person decides about, so that is what stands out. The reason is only what the agent says.
    private func needed(_ needed: Approval.Needed) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            // Over the keyboard, with large text, this is what gets shorter.
            if !request.subject.isEmpty { Text("“\(request.subject)”").font(.subheadline).foregroundStyle(.secondary).lineLimit(6).layoutPriority(-1) }
            VStack(alignment: .leading, spacing: 2) {
                Text("It will only be sent to").font(.footnote).foregroundStyle(.secondary)
                ForEach(needed.hosts, id: \.self) { Text($0).font(.system(.body, design: .monospaced).weight(.semibold)).fixedSize(horizontal: false, vertical: true) }
            }
            .accessibilityElement(children: .combine)
            SecretField(title: "Paste or type it", text: $secret)
                .padding(.horizontal, 12).frame(minHeight: 44)
                .background(Theme.sheet, in: .rect(cornerRadius: Theme.panel, style: .continuous))
                .accessibilityIdentifier("secret")
            SecretNote(text: needed.replaces == true ? "It replaces the one in the vault. The agent never sees it." : "It goes into the vault. The agent never sees it.", host: host).font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var saving: some View {
        HStack(spacing: 8) {
            ForEach(request.options.filter { $0.role == .deny }) { option in button(option, name: option.label) }
            ForEach(request.options.filter { $0.role == .allow }) { option in
                let isReady = !secret.allSatisfy(\.isWhitespace)
                button(option, name: option.label, isMain: isReady).disabled(!isReady)
            }
        }
    }

    private var permission: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                ForEach(request.options.filter { $0.role == .deny }) { option in button(option, name: "Reject") }
                ForEach(request.options.filter { $0.role == .allow }) { option in button(option, name: "Approve once", isMain: true) }
            }
            // An agent has its own words for what else it would be allowed, so those are shown as they are.
            ForEach(request.options.filter { $0.role == .allowAlways }) { option in button(option, name: option.label) }
        }
    }

    private var choices: some View {
        VStack(spacing: 8) { ForEach(request.options) { option in button(option, name: option.label) } }
    }

    private func button(_ option: Approval.Option, name: String, isMain: Bool = false) -> some View {
        Button { decide(option, request.secret != nil && option.role == .allow ? secret : nil) } label: {
            VStack(spacing: 1) {
                Text(name).font(.subheadline.weight(.semibold))
                if !option.detail.isEmpty { Text(option.detail).font(.caption).foregroundStyle(isMain ? AnyShapeStyle(Theme.onAccent.opacity(0.8)) : AnyShapeStyle(.secondary)) }
            }
            .foregroundStyle(isMain ? AnyShapeStyle(Theme.onAccent) : AnyShapeStyle(.primary))
            .multilineTextAlignment(.center)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(isMain ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.fill.tertiary), in: .rect(cornerRadius: Theme.panel, style: .continuous))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

extension Access {
    var name: String { switch self { case .ask: "Asks first"; case .edits: "Edits freely"; case .full: "Full access" } }
    var explanation: String {
        switch self {
        case .ask: "Asks before it changes files or runs commands"
        case .edits: "Changes files on its own, asks before other commands"
        case .full: "Does anything without asking"
        }
    }
}
