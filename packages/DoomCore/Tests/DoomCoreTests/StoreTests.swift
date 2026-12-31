import Foundation
import Testing
@testable import DoomCore

@Suite struct Store {
    private func folder() -> URL { FileManager.default.temporaryDirectory.appending(path: "doomspeed-\(UUID().uuidString)") }
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func info(_ id: String, _ title: String, age: Double = 0) -> ThreadInfo {
        var info = ThreadInfo(id: id, title: title, route: .model(provider: "anthropic", model: "claude-opus-5-5"), created: now)
        info.updated = now - age
        return info
    }

    private func turn(_ id: String, _ prompt: String, _ answer: String) -> Turn {
        var turn = Turn(id: id, prompt: prompt, source: "Claude Opus 5.5", status: .running, sent: now)
        turn.apply(.text(answer), at: now + 1)
        turn.apply(.finished, at: now + 2)
        return turn
    }

    @Test func whatIsWrittenIsThereNextTime() throws {
        let folder = folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        var thread = info("a", "Hello")
        thread.synced = 41
        do {
            let store = try ThreadStore(at: folder.appending(path: "history.db"))
            for index in 0..<5 { store.save(thread, [index: turn("run-\(index)", "Prompt \(index)", "Answer \(index)")]) }
            store.save(info("b", "Older", age: 60))
            store.settle()
        }
        let store = try ThreadStore(at: folder.appending(path: "history.db"))
        #expect(try store.threads() == [thread, info("b", "Older", age: 60)] && store.thread("a") == thread)
        let last = try store.turns(of: "a", limit: 2)
        #expect(last.turns.map(\.id) == ["run-3", "run-4"] && last.position == 3)
        let rest = try store.turns(of: "a", before: last.position)
        #expect(rest.turns.map(\.answer) == ["Answer 0", "Answer 1", "Answer 2"] && rest.position == 0)
        store.delete("a")
        #expect(try store.threads().map(\.id) == ["b"] && store.turns(of: "a").turns.isEmpty && store.search("Answer").isEmpty)
    }

    @Test func search() throws {
        let folder = folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try ThreadStore(at: folder.appending(path: "history.db"))
        store.save(info("a", "Trip"), [0: turn("1", "How do I get to Zürich?", "Take the night train.")])
        store.save(info("b", "100% cotton", age: 5), [0: turn("2", "Wash?", "Cold.\nNever with \"bleach\".")])
        func found(_ text: String) throws -> [String] { try store.search(text).map(\.id) }
        #expect(try found("zurich") == ["a"] && found("night tra") == ["a"] && found("BLEACH") == ["b"])
        #expect(try found("100%") == ["b"] && found("%").isEmpty && found("cotton trip").isEmpty)
        // What someone types is never a query language.
        for text in ["\"", "NEAR(", "a OR", "*", "body:", "'; DROP TABLE threads; --", "train NOT night"] { _ = try found(text) }
        #expect(try found("train").count == 1 && store.search("train")[0].excerpt.contains("night train"))
        // A new version of a turn replaces the old one.
        store.save(info("a", "Trip"), [0: turn("1", "How do I get to Bern?", "Walk.")])
        #expect(try found("zurich").isEmpty && found("bern") == ["a"])
    }

    /// An answer that is still arriving is stored often, and can be found once it is there.
    @Test func aRunningTurnIsStored() throws {
        let folder = folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try ThreadStore(at: folder.appending(path: "history.db"))
        var running = Turn(id: "1", prompt: "Sail?", source: "x", sent: now)
        store.save(info("a", "Sail"), [0: running])
        #expect(try store.search("sail").map(\.id) == ["a"])
        running.status = .running
        running.apply(.text("Yes, on Tuesday"), at: now)
        store.save(info("a", "Sail"), [0: running])
        #expect(try store.turns(of: "a").turns == [running] && store.search("tuesday").isEmpty)
        running.apply(.finished, at: now)
        store.save(info("a", "Sail"), [0: running])
        #expect(try store.search("tuesday").map(\.id) == ["a"])
    }

    @Test func aDamagedFileIsKept() throws {
        let folder = folder(), file = folder.appending(path: "history.db")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: 5000).write(to: file)
        let store = try ThreadStore(at: file)
        store.save(info("a", "New"))
        #expect(try store.threads().count == 1)
        #expect(try Data(contentsOf: #require(store.setAside)).count == 5000)
    }

    @Test func speedOfALongHistory() throws {
        let folder = folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try ThreadStore(at: folder.appending(path: "history.db")), text = String(repeating: "Some words of an answer, with **bold** and `code`.\n\n", count: 40)
        for thread in 0..<200 { for index in 0..<5 { store.save(info("t\(thread)", "Thread \(thread)", age: Double(thread)), [index: turn("\(thread)-\(index)", "Prompt \(index)", text + "needle\(thread)")]) } }
        store.settle()
        let clock = ContinuousClock()
        var turns = 0, threads = 0, found: [String] = []
        let open = try clock.measure { turns = try store.turns(of: "t100", limit: 30).turns.count }
        let list = try clock.measure { threads = try store.threads().count }
        let find = try clock.measure { found = try store.search("needle77").map(\.id) }
        #expect(turns == 5 && threads == 200 && found == ["t77"])
        print("store with 1000 turns: open \(open), list \(list), search \(find)")
        #expect(open < .milliseconds(500) && list < .milliseconds(500) && find < .milliseconds(500), "far more than it needs, even on a busy Mac")
    }
}
