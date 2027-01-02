import Foundation
import Testing
@testable import DoomCore

@Suite struct Events {
    /// The coordinator's tests read the same file. What one side changes alone breaks here or there.
    @Test func theContract() throws {
        let file = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../../../protocol/events.json")
        let events = try JSONDecoder().decode([Event].self, from: Data(contentsOf: file))
        #expect(events == [
            .starting,
            .ready(SessionInfo(id: "s1", models: [Model(id: "fast", name: "Fast", detail: "For short answers"), Model(id: "deep", name: "Deep")], current: "fast")),
            .unavailable("Sign in first."),
            .info(SessionInfo(id: "s2")),
            .title("Fix the build"),
            .usage(Usage(contextUsed: 43954, contextSize: 1_000_000, outputTokens: 89)),
            .prompt(run: "run-0001", "Fix the build"),
            .running(run: "run-0001"),
            .text("Zoë says “hi” 👩‍🚀\n"),
            .textBreak,
            .thought("The linker is missing."),
            .tool(ToolUpdate(id: "t1", kind: .run, title: "make", status: .running)),
            .tool(ToolUpdate(id: "t1", more: "cc main.c\n")),
            .tool(ToolUpdate(id: "t1", status: .done, output: "")),
            .tool(ToolUpdate(id: "t2", kind: .edit, title: "/a.txt", status: .done, changes: [FileChange(path: "/a.txt", lines: [.init(.same, "one"), .init(.removed, "two"), .init(.added, "")])])),
            .plan([PlanStep("Look", .done), PlanStep("Fix", .active), PlanStep("Test", .pending)]),
            .request(Approval(id: "7", title: "Run this command?", subject: "rm -rf build", kind: .run, options: [
                .init(id: "yes", label: "Allow once", role: .allow), .init(id: "always", label: "Always allow", role: .allowAlways),
                .init(id: "no", label: "Reject", role: .deny), .init(id: "red", label: "Red", detail: "Warm", role: .choice),
            ])),
            .request(Approval(id: "tool:1", title: "Save STRIPE_KEY?", subject: "To list the invoices.", kind: .other, options: [
                .init(id: "save", label: "Save", role: .allow), .init(id: "deny", label: "Not now", role: .deny),
            ], secret: .init(name: "STRIPE_KEY", hosts: ["api.stripe.com"], replaces: true))),
            .answered(request: "7", option: "yes"),
            .requestClosed("7"),
            .notice("The provider is busy. Trying again."),
            .finished,
            .stopped,
            .failed("Usage limit reached"),
        ])
    }

    @Test func theVaultsContract() throws {
        let file = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../../../protocol/vault.json")
        #expect(try JSONDecoder().decode(Vault.self, from: Data(contentsOf: file)) == Vault(connectors: [
            Connector(name: "linear", title: "Linear", host: "mcp.linear.app", state: .ready, key: .account, tools: [.init(name: "list_issues", title: "List issues", reads: true), .init(name: "create_issue")]),
            Connector(name: "notes", title: "Notes", host: "notes.example", ask: .always, off: true, state: .signIn),
            Connector(name: "wiki", title: "Wiki", host: "wiki.example:8443", ask: .never, state: .failed, text: "It didn’t answer in time.", key: .key),
        ], secrets: [
            .init(name: "STRIPE_KEY", hosts: ["api.stripe.com", "files.stripe.com"], created: 1_798_761_600_000, used: 1_798_848_000_000),
            .init(name: "NPM_TOKEN", hosts: ["registry.npmjs.org"], created: 1_798_761_600_000),
        ]))
    }

    /// A newer host may say more than this app knows.
    @Test func whatIsNewIsLeftOut() throws {
        let entries = try JSONDecoder().decode([Entry].self, from: Data("""
        [{"seq": 1, "at": 1500, "kind": "hologram", "beam": 7},
         {"seq": 2, "at": 1600, "kind": "tool", "tool": {"id": "a", "kind": "telepathy", "status": "running"}, "from": "x"},
         {"seq": 3, "at": 1700, "kind": "request", "request": {"id": "1", "title": "?", "kind": "run", "options": [{"id": "a", "label": "Allow all", "role": "allowForever"}]}}]
        """.utf8))
        #expect(entries[0] == Entry(seq: 1, at: Date(timeIntervalSince1970: 1.5), event: nil))
        #expect(entries[1].event == .tool(ToolUpdate(id: "a", kind: .other, status: .running)))
        guard case .request(let request) = entries[2].event else { Issue.record("no request"); return }
        #expect(!request.isPermission, "a role this app doesn't know is not offered as a plain yes")
    }
}

@Suite struct Turns {
    private let start = Date(timeIntervalSince1970: 1000)

    private func turn(_ events: [Event]) -> Turn {
        var turn = Turn(id: "run-0001", prompt: "p", source: "Claude Code", sent: start)
        for (index, event) in events.enumerated() { turn.apply(event, at: start + Double(index)) }
        return turn
    }

    @Test func aWholeRun() {
        let approval = Approval(id: "7", title: "Run this command?", subject: "ls", kind: .run, options: [.init(id: "yes", label: "Allow once", role: .allow)])
        let result = turn([
            .running(run: "run-0001"), .thought("Hm"), .thought("m."), .text("\n\nLet me"), .text(" look."), .textBreak, .text("\nNow."),
            .tool(ToolUpdate(id: "t", kind: .run, title: "ls", status: .running)), .request(approval), .answered(request: "7", option: "yes"),
            .tool(ToolUpdate(id: "t", more: "a\n")), .tool(ToolUpdate(id: "t", more: "b\n")), .text("Done"), .usage(Usage(contextUsed: 9)), .usage(Usage(outputTokens: 3)), .finished,
            .text("too late"),
        ])
        #expect(result.parts == [
            .thought("Hmm."), .text(MarkdownStream("Let me look.")), .text(MarkdownStream("Now.")),
            .tool(ToolCall(id: "t", kind: .run, title: "ls", status: .done, output: "a\nb\n")),
            .decision(title: "Run this command?", subject: "ls", choice: "Allow once", role: .allow), .text(MarkdownStream("Done")),
        ])
        #expect(result.status == .finished && result.first == 1 && result.duration == 15)
        #expect(result.usage == Usage(contextUsed: 9, outputTokens: 3))
        #expect(result.answer == "Let me look.\n\nNow.\n\nDone")
    }

    @Test func whatIsAllowedFromNowOnStaysInTheThread() {
        let always = Approval.Option(id: "always", label: "Always allow", detail: "ls *, in this thread", role: .allowAlways)
        let approval = Approval(id: "7", title: "Run this command?", subject: "ls", kind: .run, options: [always])
        #expect(turn([.request(approval), .answered(request: "7", option: "always")]).parts == [
            .decision(title: "Run this command?", subject: "ls", choice: "Always allow: ls *, in this thread", role: .allowAlways),
        ])
    }

    @Test func whichFilesItWasAboutStaysInTheThread() {
        func subject(_ subject: String, _ paths: String...) -> String? {
            let yes = Approval.Option(id: "yes", label: "Allow once", role: .allow)
            let approval = Approval(id: "7", title: "Change these files?", subject: subject, kind: .edit, changes: paths.map { FileChange(path: $0, lines: []) }, options: [yes])
            guard case .decision(_, let subject, _, _) = turn([.request(approval), .answered(request: "7", option: "yes")]).parts.first else { return nil }
            return subject
        }
        #expect(subject("", "/a.txt", "/b.txt") == "/a.txt\n/b.txt")
        #expect(subject("And anything else in /c", "/a.txt") == "/a.txt\nAnd anything else in /c")
        #expect(subject("/a.txt", "/a.txt") == "/a.txt")
        #expect(subject("And anything else in /app-backup", "/app") == "/app\nAnd anything else in /app-backup")
    }

    @Test func aCallThatWasCutOffDidNotSucceed() {
        let call = Event.tool(ToolUpdate(id: "t", kind: .run, title: "deploy", status: .running))
        #expect(turn([call, .failed("The worker restarted.")]).parts == [.tool(ToolCall(id: "t", kind: .run, title: "deploy", status: .failed))])
        #expect(turn([call, .stopped]).approvals.isEmpty)
    }

    @Test func turnsSurviveBeingStored() throws {
        let result = turn([
            .text("# Hi\n\n- a"), .thought("t"), .notice("n"), .plan([PlanStep("Look", .active)]),
            .tool(ToolUpdate(id: "t", kind: .edit, title: "a", changes: [FileChange(path: "a", lines: [.init(.added, "x")])])), .failed("why"),
        ])
        #expect(try JSONDecoder().decode(Turn.self, from: JSONEncoder().encode(result)) == result)
    }

    @Test func toolOutputIsBounded() {
        var call = ToolCall(id: "a", kind: .run, title: "yes")
        for _ in 0..<100 { call.apply(ToolUpdate(id: "a", more: String(repeating: "y\n", count: 10_000))) }
        #expect(call.output.utf8.count <= ToolCall.outputLimit + 3)
    }
}

@Suite struct Journals {
    private let entries: [Entry] = {
        let events: [Event?] = [
            .starting, .ready(SessionInfo(id: "x", models: [Model(id: "m", name: "M")], current: "m")),
            .prompt(run: "run-0001", "First line\nsecond"), .running(run: "run-0001"), .text("One"), nil, .text(" two"), .finished,
            .title("Better title"), .prompt(run: "run-0002", "again"), .running(run: "run-0002"), .text("Three"),
        ]
        return events.enumerated().map { Entry(seq: UInt64($0 + 1), at: Date(timeIntervalSince1970: Double($0)), event: $1) }
    }()

    private func empty() -> Conversation { Conversation(info: ThreadInfo(id: "thread-01", route: nil, created: Date(timeIntervalSince1970: 0))) }

    private func whole() -> Conversation {
        var all = empty()
        for entry in entries { all.apply(entry, source: "Codex") }
        return all
    }

    @Test func everythingArrives() {
        let all = whole()
        #expect(all.info.synced == 12 && all.info.title == "Better title" && all.agentIsReady && all.session.current == "m")
        #expect(all.turns.map(\.answer) == ["One two", "Three"] && all.turns.map(\.status) == [.finished, .running] && all.isBusy)
        #expect(all.turns[0].duration == 5)
        #expect(all.history == [Message(.user, "First line\nsecond"), Message(.assistant, "One two")])
    }

    /// The line can break anywhere, and what was already there can come again.
    @Test func cutsAndRepeatsChangeNothing() {
        for cut in 0...entries.count {
            for overlap in 0...cut {
                var thread = empty()
                for entry in entries[..<cut] { thread.apply(entry, source: "Codex") }
                for entry in entries[(cut - overlap)...] { thread.apply(entry, source: "Codex") }
                #expect(thread == whole(), "cut at \(cut), \(overlap) again")
            }
        }
    }

    @Test func nothingIsAppliedAfterAGap() {
        var thread = empty()
        thread.apply(entries[0], source: "")
        let before = thread
        #expect(thread.apply(entries[2], source: "") == .gap && thread == before)
    }

    /// The prompt is on screen before the host has it, and is the same turn afterwards.
    @Test func aPromptFromHereIsNotShownTwice() {
        var thread = empty()
        thread.turns = [Turn(id: "run-0001", prompt: "First line\nsecond", source: "Codex", sent: Date(timeIntervalSince1970: -50))]
        thread.info.title = "First line"
        #expect(thread.apply(entries[0], source: "") == .applied(turn: nil))
        for entry in entries.dropFirst() { thread.apply(entry, source: "Codex") }
        #expect(thread.turns.count == 2 && thread.turns[0].first == 2, "the host's clock counts, not the phone's")
    }

    /// Something typed while the agent still answers must not catch that answer.
    @Test func eventsDoNotReachATurnTheHostDoesNotHave() {
        var thread = empty()
        for entry in entries[..<5] { thread.apply(entry, source: "Codex") }
        thread.turns.append(Turn(id: "run-0009", prompt: "next", source: "Codex", sent: Date()))
        for entry in entries[5..<8] { thread.apply(entry, source: "Codex") }
        #expect(thread.turns.map(\.answer) == ["One two", ""] && thread.turns.map(\.status) == [.finished, .sending])
    }
}
