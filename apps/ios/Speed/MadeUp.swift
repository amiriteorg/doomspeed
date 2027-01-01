import DoomCore
import Foundation

/// Threads that nobody wrote, in the sizes that real ones have.
enum MadeUp {
    static let words = "the quick agent reads every file before it changes one and then says what it did so that nobody has to guess which part of the system was slow or why a test failed on the second try while the first was fine".split(separator: " ").map(String.init)

    static func sentence(_ seed: Int, _ count: Int) -> String {
        let text = (0..<count).map { words[(seed * 7 + $0 * 13 + $0 * $0) % words.count] }.joined(separator: " ")
        return text.prefix(1).uppercased() + text.dropFirst() + "."
    }

    static func code(_ seed: Int, _ lines: Int) -> String {
        let some = ["func load\(seed)(from url: URL) async throws -> Data {", "    let (data, answer) = try await session.data(from: url)", "    // Nothing is kept if the server says no.", "    guard (answer as? HTTPURLResponse)?.statusCode == 200 else { throw Problem(\"refused\") }", "    for index in 0..<data.count where data[index] == 0x0A { lines += 1 }", "    return data", "}", ""]
        return "```swift\n" + (0..<lines).map { some[$0 % some.count] }.joined(separator: "\n") + "\n```"
    }

    static func table(_ seed: Int, _ rows: Int) -> String {
        "| Path | Before | After | Note |\n|---|---|---|---|\n" + (0..<rows).map { "| `part\($0)` | \(seed * 3 + $0) ms | \($0 + 1) ms | \(sentence($0, 4)) |" }.joined(separator: "\n")
    }

    /// Like a long answer about code: words, lists, code, a table.
    static func answer(_ seed: Int) -> String {
        [
            "## What \(seed) is about", sentence(seed, 40) + " It is **important** to call `load()` first, see [the page](https://example.com).", sentence(seed + 1, 60),
            (0..<5).map { "- \(sentence(seed + $0, 12)) `value\($0)`" }.joined(separator: "\n"), code(seed, 20), sentence(seed + 2, 50), table(seed, 9), "### After that",
            (1...4).map { "\($0). \(sentence(seed + $0, 16))" }.joined(separator: "\n"), sentence(seed + 3, 45),
        ].joined(separator: "\n\n")
    }

    static func turn(_ seed: Int, _ text: String, at date: Date) -> Turn {
        var turn = Turn(id: ThreadInfo.newID(), prompt: sentence(seed, 9), source: "Speed 1, Speed", sent: date)
        turn.apply(.running(run: turn.id), at: date)
        turn.apply(.text(text), at: date)
        turn.apply(.finished, at: date.addingTimeInterval(8))
        return turn
    }

    static func agentTurn(_ seed: Int, at date: Date) -> Turn {
        var turn = Turn(id: ThreadInfo.newID(), prompt: sentence(seed, 14), source: "Claude Code, hostile", sent: date)
        turn.apply(.running(run: turn.id), at: date)
        turn.apply(.plan((0..<5).map { PlanStep(sentence($0, 6), .done) }), at: date)
        for step in 0..<12 {
            turn.apply(.textBreak, at: date)
            turn.apply(.text(sentence(seed + step, 24)), at: date)
            for call in 0..<(step % 5 + 1) {
                let id = "\(seed)-\(step)-\(call)", isEdit = call % 2 == 1
                turn.apply(.tool(ToolUpdate(id: id, kind: isEdit ? .edit : .run, title: isEdit ? "services/internal/part\(call).go" : "go test ./internal/part\(call)", status: .done, output: isEdit ? nil : String(repeating: "ok  \tpart 0.4s\n", count: 60),
                    changes: isEdit ? [FileChange(path: "services/internal/part\(call).go", lines: (0..<30).map { FileChange.Line($0 % 5 == 0 ? .added : $0 % 7 == 0 ? .removed : .same, "\tline \($0) of the file") })] : nil)), at: date)
            }
        }
        turn.apply(.textBreak, at: date)
        turn.apply(.text(answer(seed)), at: date)
        turn.apply(.finished, at: date.addingTimeInterval(90))
        return turn
    }

    static let provider = Provider(id: "custom-speed", name: "Speed", base: URL(string: "http://127.0.0.1:\(FakeModel.port)/v1")!)
    static let model = Route.model(provider: "custom-speed", model: "speed-1")

    static func put(_ value: some Encodable, _ key: String) { UserDefaults.standard.set(try! JSONEncoder().encode(value), forKey: key) }

    static func write(to folder: URL) throws {
        try? FileManager.default.removeItem(at: folder)
        let store = try ThreadStore(at: folder.appending(path: "threads.db")), now = Date()
        func add(_ id: String, _ title: String, _ age: Double, _ turns: [Turn]) {
            var info = ThreadInfo(id: id, title: title, route: model, created: now.addingTimeInterval(-age))
            info.updated = now.addingTimeInterval(-age)
            store.save(info, Dictionary(uniqueKeysWithValues: turns.enumerated().map { ($0, $1) }))
        }
        for index in 0..<500 { add("plain-\(index)", sentence(index, 6), Double(index + 10) * 3000, (0..<2).map { turn(index + $0, sentence(index + $0, 60), at: now) }) }
        add("short", "Short", 60, [turn(1, sentence(1, 30), at: now)])
        add("long", "Long", 70, (0..<40).map { turn($0, answer($0), at: now) })
        add("agent", "Agent", 80, (0..<12).map { agentTurn($0, at: now) })
        add("table", "Table", 90, [turn(3, table(3, 120), at: now)])
        store.settle()
        put([provider], "providers")
        put(["custom-speed": (1...400).map { Model(id: "speed-\($0)", name: "Speed \($0)") }], "models")
        put(model, "route")
        UserDefaults.standard.removeObject(forKey: "thread")
        UserDefaults.standard.synchronize()
    }
}
