import Foundation
import Testing
@testable import DoomCore

/// What the thread shows is made of rows, and only those near the screen are built.
@Suite struct RowTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    private static func text(_ blocks: Int) -> String { (0..<blocks).map { "Passage \($0), and what it says." }.joined(separator: "\n\n") }

    private static func turn(_ id: String, _ events: [Event]) -> Turn {
        var turn = Turn(id: id, prompt: "Prompt \(id)", source: "Claude Code", status: .running, sent: now)
        for event in events { turn.apply(event, at: now + 1) }
        return turn
    }

    private static func name(_ row: Row) -> String {
        switch row.content {
        case .prompt: "prompt"
        case .plan: "plan"
        case .words(let blocks, let above): "words \(blocks.count)\(above == nil ? "" : " below others")"
        case .thought: "thought"
        case .tools(let calls): "tools " + calls.map(\.id).joined(separator: " ")
        case .notice: "notice"
        case .decision(_, _, let choice): "decision \(choice)"
        case .waiting: "waiting"
        case .ending: "ending"
        }
    }

    @Test func everyPartHasItsPlace() {
        var turn = Self.turn("a", [.text(Self.text(14))])
        turn.plan = [PlanStep("Look", .active)]
        let more: [Turn.Part] = [
            .thought("Hm."), .tool(ToolCall(id: "1")), .decision(title: "Run", subject: "ls", choice: "Allowed", role: .allow), .tool(ToolCall(id: "2")), .tool(ToolCall(id: "3")),
            .text(MarkdownStream("Words.")), .tool(ToolCall(id: "4")), .decision(title: "Run", subject: "rm", choice: "Rejected", role: .deny), .notice("Compacted"),
        ]
        turn.parts += more
        let answer = ["prompt", "plan", "words 6", "words 6 below others", "words 2 below others", "thought", "tools 1 2 3", "words 1", "tools 4", "decision Rejected", "notice"]
        #expect(turn.rows(isLast: true).map(Self.name) == answer + ["waiting"] && turn.rows(isLast: false).map(Self.name) == answer)
        turn.end(.finished, at: Self.now + 2)
        let rows = turn.rows(isLast: true)
        #expect(rows.map(Self.name) == answer + ["waiting", "ending"] && Set(rows.map(\.id)).count == rows.count && rows.allSatisfy { $0.height > 0 })
        let blocks = rows.flatMap { row -> [MarkdownBlock.Content] in if case .words(let blocks, _) = row.content { blocks.map(\.content) } else { [] } }
        #expect(blocks == turn.parts.flatMap { part -> [MarkdownBlock.Content] in if case .text(let text) = part { text.blocks.map(\.content) } else { [] } })
    }

    /// Only what comes next is lit. An agent often ends without saying that the last step is done.
    @Test func noStepIsUnderWayAfterTheEnd() {
        var turn = Self.turn("a", [.plan([PlanStep("Look", .done), PlanStep("Fix", .active), PlanStep("Test", .pending)])])
        func steps() -> [PlanStep.Status] { turn.rows(isLast: true).flatMap { row -> [PlanStep] in if case .plan(let steps) = row.content { steps } else { [] } }.map(\.status) }
        #expect(steps() == [.done, .active, .pending])
        turn.end(.finished, at: Self.now + 2)
        #expect(steps() == [.done, .pending, .pending])
    }

    /// A row with another id is a new view, and the system builds all of it again.
    @Test func whatIsThereStaysWhileAnAnswerGrows() {
        var turn = Self.turn("a", []), last: [Row.ID] = []
        for piece in Self.text(20).split(separator: " ") {
            turn.apply(.text(piece + " "), at: Self.now + 1)
            let ids = turn.rows(isLast: true).filter { Self.name($0) != "waiting" }.map(\.id)
            #expect(ids.starts(with: last))
            last = ids
        }
        #expect(last.count == 5)
    }

    /// The thread opens with its end. Everything above it comes when somebody looks there, also what is only in the store.
    @Test @MainActor func lookingUpFindsEveryRowOnce() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "doomspeed-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try ThreadStore(at: folder.appending(path: "threads.db"))
        let turns = (0..<40).map { index in
            var turn = Self.turn("run-\(index)", [.text(Self.text(index == 38 ? 90 : 1))])
            turn.end(.finished, at: Self.now + 2)
            return turn
        }
        store.save(ThreadInfo(id: "long", title: "Long", route: nil, created: Self.now), Dictionary(uniqueKeysWithValues: turns.enumerated().map { ($0, $1) }))
        store.settle()
        let defaults = UserDefaults(suiteName: "doomspeed-\(UUID().uuidString)")!
        let app = Workspace(store: store, connections: Connections(secrets: SecretsInMemory(), defaults: defaults), defaults: defaults)
        app.select("long")
        let thread = app.current!
        let all = turns.enumerated().flatMap { $1.rows(isLast: $0 == 39) }

        var start = try #require(thread.start(reaching: 900)), steps: [Int] = []
        #expect(thread.turns.count == 12 && start.turn == "run-38")
        while true {
            let next = thread.start(above: start)
            guard next != start else { break }
            let from = try #require(all.firstIndex { $0.id == next }), to = try #require(all.firstIndex { $0.id == start })
            steps.append(to - from)
            start = next
            guard steps.count < all.count else { break }
        }
        #expect(start == all[0].id && steps.allSatisfy { 1...6 ~= $0 } && thread.turns.count == 40 && !thread.hasEarlier)
        // What was added for somebody who looked up goes away again at the end.
        #expect(thread.start(reaching: 900)?.turn == "run-38")
    }
}
