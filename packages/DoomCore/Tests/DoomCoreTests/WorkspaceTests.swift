import Foundation
import Observation
import Testing
@testable import DoomCore

/// What a person does, without the views: typing, sending, stopping, leaving and coming back.
@Suite @MainActor struct WorkspaceTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "doomspeed-\(UUID().uuidString)")
    private let secrets = SecretsInMemory(), defaults = UserDefaults(suiteName: "doomspeed-\(UUID().uuidString)")!

    /// A server ends with the last one who knows it, and most tests only need what it says.
    private let servers = Shared<[TestServer]>([]), stores = Shared<[ThreadStore]>([])

    /// The same phone each time, so a second one is the app after it was ended.
    private func launch() throws -> Workspace {
        // In the app, leaving it does this.
        stores.withLock { $0 }.forEach { $0.settle() }
        let store = try ThreadStore(at: folder.appending(path: "threads.db"))
        stores.withLock { $0.append(store) }
        return Workspace(store: store, connections: Connections(secrets: secrets, defaults: defaults), defaults: defaults)
    }

    private nonisolated static func piece(_ text: String) -> String { #"{"choices":[{"delta":{"content":"\#(text)"}}]}"# }

    /// A provider that repeats the last prompt, word by word.
    private func provider(pause: Duration = .zero, stays: Bool = false) async throws -> (TestServer, Provider) {
        let server = try await TestServer { request in
            if request.path == "/models" { return .json(["data": [["id": "echo"]]]) }
            let prompt = request.json["messages"].array.last?["content"].string ?? ""
            let words = prompt.split(separator: " ").map { Self.piece("\($0) ") }
            return .events(stays ? words : words + [#"{"choices":[{"delta":{},"finish_reason":"stop"}]}"#, "[DONE]"], pause: pause, stays: stays)
        }
        servers.withLock { $0.append(server) }
        return (server, Provider(id: "custom-echo", name: "Echo", base: server.url))
    }

    private func until(_ what: String, _ condition: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(15)
        while !condition() {
            guard .now < end else { throw Problem("never happened: \(what)") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func aModelAnswersAndRemembers() async throws {
        let (server, echo) = try await provider()
        let app = try launch()
        #expect(app.current.route == nil)
        try await app.connections.add(echo, key: "k")
        app.choose(.model(provider: echo.id, model: "echo"))
        let thread = app.current!
        for prompt in ["one two", "three four"] {
            thread.draft = prompt
            thread.submit()
            #expect(thread.draft.isEmpty && thread.isRunning)
            try await until("answered") { !thread.isRunning }
        }
        #expect(thread.turns.map(\.turn.answer) == ["one two ", "three four "] && thread.turns.allSatisfy { $0.turn.status == .finished && $0.turn.source == "echo, Echo" })
        let sent = server.requests.last!.json["messages"].array.compactMap { $0["content"].string }
        #expect(sent == ["one two", "one two ", "three four"])
        #expect(app.threads.map(\.title) == ["one two"])

        let again = try launch()
        #expect(again.current.id == thread.id && again.current.turns.map(\.turn) == thread.turns.map(\.turn) && again.current.route == thread.route)
    }

    /// A model is told everything, also what was too far up to be loaded.
    @Test func aLongThreadIsSentWhole() async throws {
        let (server, echo) = try await provider()
        var app = try launch()
        try await app.connections.add(echo, key: "k")
        app.choose(.model(provider: echo.id, model: "echo"))
        for index in 0..<30 {
            app.current.draft = "number \(index)"
            app.current.submit()
            try await until("answered") { !app.current.isRunning }
        }
        app = try launch()
        let thread = app.current!
        #expect(thread.turns.count == 12 && thread.hasEarlier && thread.turns[0].turn.prompt == "number 18")
        thread.draft = "last"
        thread.submit()
        try await until("answered") { !thread.isRunning }
        // The list of models can be asked for at any time, also after the prompt.
        #expect(server.requests.last { $0.method == "POST" }!.json["messages"].array.count == 61 && !thread.hasEarlier)
        app = try launch()
        app.current.loadEarlier()
        #expect(app.current.turns.map(\.turn.prompt) == (0..<30).map { "number \($0)" } + ["last"])
    }

    /// Words can come faster than the screen shows pictures. They are shown together then, and none is missing.
    @Test func aFastAnswerIsShownOncePerPicture() async throws {
        let (_, echo) = try await provider(pause: .milliseconds(1))
        let app = try launch()
        try await app.connections.add(echo, key: "k")
        app.choose(.model(provider: echo.id, model: "echo"))
        let words = (0..<300).map(String.init).joined(separator: " "), start = ContinuousClock.now
        app.current.draft = words
        app.current.submit()
        try await until("answered") { !app.current.isRunning }
        let pictures = Double(app.measurements.summaries.first { $0.kind == .apply }?.count ?? 0)
        #expect(pictures > 0 && pictures <= (ContinuousClock.now - start) / .seconds(1) * 120 + 1)
        #expect(app.current.turns[0].turn.answer == words + " ")
    }

    /// Whoever hears about a key is laid out again for it, so nobody does unless something around the field changes.
    @Test func onlyWhatChangesTheScreenIsAnnounced() throws {
        let app = try launch(), thread = app.current!
        func changes(_ change: () -> Void) -> Bool {
            let heard = Shared(false)
            withObservationTracking { _ = (thread.draft, thread.given, thread.hasDraft, thread.hasWords, thread.reading) } onChange: { heard.withLock { $0 = true } }
            change()
            return heard.withLock { $0 }
        }
        #expect(changes { thread.type(" ") } && thread.hasDraft && !thread.hasWords)
        #expect(changes { thread.type(" w") } && thread.hasWords)
        #expect(!changes { thread.type(" why") } && thread.draft == " why")
        #expect(changes { thread.draft = "from elsewhere" })
        #expect(changes { thread.type("12 km in miles") } && thread.reading != nil)
        #expect(changes { thread.type("") } && !thread.hasDraft && !thread.hasWords && thread.reading == nil)
    }

    @Test func stoppingKeepsWhatArrived() async throws {
        let (server, echo) = try await provider(stays: true)
        let app = try launch()
        try await app.connections.add(echo, key: "k")
        app.choose(.model(provider: echo.id, model: "echo"))
        let thread = app.current!
        thread.draft = "one two"
        thread.submit()
        try await until("two words") { thread.turns[0].turn.answer == "one two " }
        thread.draft = "next"
        thread.submit()
        thread.draft = "being typed"
        #expect(thread.queue == ["next"])
        thread.stop()
        try await until("stopped") { !thread.isRunning }
        #expect(thread.turns[0].turn.status == .stopped && thread.turns[0].turn.answer == "one two ")
        // Nothing that was written is lost, and nothing is sent that nobody wants anymore.
        #expect(thread.queue.isEmpty && thread.draft == "next\n\nbeing typed" && thread.turns.count == 1)
        try await until("the provider hears about it") { server.hungUp == 1 }
    }

    @Test func aQueuedPromptIsSentAfterwards() async throws {
        let (_, echo) = try await provider(pause: .milliseconds(20))
        let app = try launch()
        try await app.connections.add(echo, key: "k")
        app.choose(.model(provider: echo.id, model: "echo"))
        let thread = app.current!
        for prompt in ["first of them", "second"] { thread.draft = prompt; thread.submit() }
        thread.draft = "being typed"
        try await until("both answered") { thread.turns.count == 2 && !thread.isRunning }
        #expect(thread.turns.map(\.turn.answer) == ["first of them ", "second "] && thread.draft == "being typed")
    }

    /// More threads than the list has are still there, and search finds them.
    @Test func theOldestThreadOpensFromSearch() throws {
        var app = try launch()
        let oldest = ThreadInfo(title: "needle", route: nil, created: .distantPast)
        app.store.save(oldest, [0: Turn(id: "t", prompt: "needle", instant: InstantEngine().read("2+2")?.instant, source: "", sent: .distantPast)])
        for index in 0..<500 { app.store.save(ThreadInfo(title: "recent \(index)", route: nil, created: Date())) }
        app = try launch()
        #expect(app.threads.count == 500)
        app.select(app.search("needle")[0].id)
        #expect(app.current.id == oldest.id && app.current.turns.count == 1)
        app.delete(oldest.id)
        app.store.settle()
        #expect(app.search("needle").isEmpty)
    }

    @Test func leavingInTheMiddleIsNotTakenForAnEnd() async throws {
        let (_, echo) = try await provider(stays: true)
        let app = try launch()
        try await app.connections.add(echo, key: "k")
        app.choose(.model(provider: echo.id, model: "echo"))
        app.current.draft = "one two"
        app.current.submit()
        try await until("two words") { app.current.turns[0].turn.answer == "one two " }
        app.current.draft = "and then"
        app.current.submit()
        app.current.draft = "half a thou"
        app.pause()
        let again = try launch()
        #expect(again.current.turns[0].turn.status == .unknown && again.current.turns[0].turn.answer == "one two " && again.current.draft == "and then\n\nhalf a thou")
        // It isn't asked again by itself, because that could cost twice.
        #expect(!again.current.isRunning)
    }

    @Test func aCompleteAnswerStaysOnThePhone() async throws {
        let (server, echo) = try await provider()
        let app = try launch()
        let thread = app.current!
        // Works without any connection.
        thread.draft = "how far is tokyo from paris"
        #expect(thread.keepsInstant)
        let id = thread.draftID
        thread.submit()
        #expect(thread.turns.map(\.id) == [id] && thread.turns[0].turn.instant?.headline.isEmpty == false && thread.turns[0].turn.status == .finished)
        try await app.connections.add(echo, key: "k")
        app.choose(.model(provider: echo.id, model: "echo"))
        #expect(!server.requests.contains { $0.path != "/models" })
        app.current.draft = "how far is tokyo from paris"
        app.current.submit(.model)
        try await until("answered") { !app.current.isRunning }
        #expect(app.current.turns.last!.turn.answer == "how far is tokyo from paris ")
        #expect(server.requests.last!.json["messages"].array.count == 3)
    }

    @Test func aRefusedKeyIsSaidAndCanBeTriedAgain() async throws {
        let works = Shared(false)
        let server = try await TestServer { request in
            if request.path == "/models" { return .json(["data": [["id": "m"]]]) }
            return works.withLock { $0 } ? .events([Self.piece("Yes"), "[DONE]"]) : .json(["error": ["message": "Wrong key.", "code": "invalid_api_key"]], status: 401)
        }
        let app = try launch()
        try await app.connections.add(Provider(id: "custom-x", name: "X", base: server.url), key: "k")
        app.choose(.model(provider: "custom-x", model: "m"))
        let thread = app.current!
        thread.draft = "is it on"
        thread.submit()
        try await until("failed") { !thread.isRunning }
        guard case .failed(let reason) = thread.turns[0].turn.status else { Issue.record("not failed"); return }
        #expect(reason.contains("Wrong key.") && server.requests.count { $0.path != "/models" } == 1)
        works.withLock { $0 = true }
        thread.sendAgain()
        try await until("answered") { !thread.isRunning }
        #expect(thread.turns.map(\.turn.prompt) == ["is it on", "is it on"] && thread.turns[1].turn.answer == "Yes" && thread.turns[0].id != thread.turns[1].id)
    }

    // MARK: Hosts

    /// A host with one thread. `drops` answers to a run get lost on the way back, although the run was started.
    private final class FakeHost: Sendable {
        /// The entry with the number `lost` is left out once.
        struct State { var journal: [String] = [], lost = 0, comesAtOnce = false, runs: [String] = [], posts = 0, exists = false, deleted = 0, answers = true, arrives = true }
        let state = Shared(State())

        func add(_ entry: String) { state.withLock { $0.journal.append("{\"seq\":\($0.journal.count + 1),\"at\":1700000000000,\(entry)}") } }

        func server() async throws -> TestServer {
            try await TestServer { [state] request in
                let session = #"{"id":"x","worker":"w","agent":"a","access":"ask","created":1,"updated":1,"seq":0}"#
                let answer = TestServer.Reply(pieces: [Data(session.utf8)])
                switch (request.method, request.path.split(separator: "/").last!) {
                case ("POST", "pair"): return .json(["version": 1, "token": "t", "device": "d"])
                case ("GET", "fleet"): return .json(["version": 1, "workers": []] as [String: Any])
                case ("GET", "sessions"):
                    return .init(pieces: [Data((state.withLock { $0.exists } ? #"[{"id":"listed","title":"Listed","worker":"w","agent":"a","access":"ask","created":1,"updated":1,"seq":4}]"# : "[]").utf8)])
                case ("GET", "events"):
                    let after = Int(request.query["after"]!)!
                    return state.withLock { state in
                        guard state.exists else { return .json(["error": "There is no such thread."], status: 404) }
                        defer { state.lost = 0 }
                        let entries = state.journal.enumerated().dropFirst(after).filter { $0.offset + 1 != state.lost }.map(\.element)
                        let events = entries + [#"{"kind":"live","seq":\#(state.journal.count),"online":true}"#]
                        return .events(state.comesAtOnce ? [events.joined(separator: "\n\ndata: ")] : events)
                    }
                case ("POST", "runs"):
                    let run = request.json["id"].string!, prompt = request.json["prompt"].string!
                    return state.withLock { state in
                        state.posts += 1
                        if state.arrives, !state.runs.contains(run) {
                            state.runs.append(run)
                            for entry in [#""kind":"prompt","run":"\#(run)","text":"\#(prompt)""#, #""kind":"running","run":"\#(run)""#, #""kind":"text","text":"Done.""#, #""kind":"finished""#] {
                                state.journal.append("{\"seq\":\(state.journal.count + 1),\"at\":1700000000000,\(entry)}")
                            }
                        }
                        return state.answers ? answer : .init(status: 502, pieces: [])
                    }
                case ("DELETE", _): return state.withLock { $0.deleted += 1; $0.exists = false; return .json([:] as [String: Any]) }
                case ("PUT", _): return state.withLock { $0.exists = true; return answer }
                default: return answer
                }
            }
        }
    }

    private func pair(_ app: Workspace, _ server: TestServer) async throws {
        let host = try await app.connections.pair(Pairing(address: server.url, key: "k"))
        app.choose(.agent(AgentRoute(host: host.id, worker: "w", agent: "a")))
    }

    @Test func anAgentAnswersThroughTheHost() async throws {
        let host = FakeHost(), server = try await host.server(), app = try launch()
        try await pair(app, server)
        let thread = app.current!
        thread.draft = "go"
        thread.submit()
        try await until("answered") { !thread.isRunning }
        #expect(thread.turns.map(\.turn.answer) == ["Done."] && thread.isBound && thread.info.synced == 4)
        try await until("live") { thread.line == .live(workerIsOnline: true) }
        let again = try launch()
        again.current.follow()
        try await until("live") { again.current.line == .live(workerIsOnline: true) }
        #expect(again.current.turns.map(\.turn) == thread.turns.map(\.turn))
    }

    /// The thread is opened on the host while somebody types, and the access can be lowered after that. What the screen
    /// shows when the prompt is sent is what holds.
    @Test func theAccessOnTheScreenGoesWithThePrompt() async throws {
        let host = FakeHost(), server = try await host.server(), app = try launch()
        try await pair(app, server)
        let thread = app.current!
        func heard() -> [String] { server.requests.filter { $0.path.hasSuffix("/runs") || $0.method == "PATCH" }.compactMap { $0.json["access"].string } }
        thread.adjust { $0.access = .full }
        thread.draft = "go"
        try await until("the thread is open on the host") { server.requests.contains { $0.method == "PUT" } }
        thread.adjust { ($0.access, $0.model) = (.ask, "first") }
        thread.submit()
        #expect(thread.isRunning)
        // While the prompt is on its way, nothing is known of the thread yet.
        thread.adjust { ($0.access, $0.model) = (.edits, "second") }
        try await until("answered") { !thread.isRunning }
        try await until("the host knows the last choice") { heard().last == "edits" }
        #expect(server.requests.first { $0.path.hasSuffix("/runs") }!.json["model"].string == "first")
        // Several changes at once arrive in the order in which they were made, and before the next prompt.
        for access in [Access.full, .ask, .full, .ask] { thread.adjust { $0.access = access } }
        thread.draft = "again"
        thread.submit()
        try await until("answered") { !thread.isRunning }
        let last = server.requests.last { $0.path.hasSuffix("/runs") }!
        #expect(last.json["access"].string == "ask" && heard().last == "ask")
        #expect(host.state.withLock { $0.posts } == 2)
    }

    /// The run goes on while the app is closed, and what was meant to follow it does.
    @Test func whatWaitsForARunSurvivesTheApp() async throws {
        let host = FakeHost(), server = try await host.server()
        var app = try launch()
        try await pair(app, server)
        var info = ThreadInfo(title: "At work", route: app.current.route, created: Date())
        info.synced = 2
        app.store.save(info, [0: Turn(id: "run-00001", prompt: "go", source: "", status: .running, sent: info.created)])
        host.state.withLock { $0.exists = true }
        for entry in [#""kind":"prompt","run":"run-00001","text":"go""#, #""kind":"running","run":"run-00001""#] { host.add(entry) }
        app = try launch()
        app.select(info.id)
        app.current.draft = "and then"
        app.current.submit()
        #expect(app.current.queue == ["and then"])
        app.pause()
        host.add(#""kind":"finished""#)
        app = try launch()
        #expect(app.current.queue == ["and then"] && host.state.withLock { $0.posts } == 0)
        app.current.follow()
        try await until("the next one is answered") { app.current.turns.count == 2 && !app.current.isRunning }
        #expect(app.current.turns[1].turn.prompt == "and then" && app.current.queue.isEmpty && host.state.withLock { $0.posts } == 1)
        app.pause()
        #expect(try launch().current.queue.isEmpty)
    }

    /// While this phone was away, its run ended and another phone asked something. The host says so in one go, or leaves out
    /// that the thread is at work again.
    @Test(arguments: [(end: "finished", lost: 0), ("finished", 4), ("failed", 0)]) func whatWaitsDoesNotGetInTheWay(_ end: String, _ lost: Int) async throws {
        let host = FakeHost(), server = try await host.server()
        var app = try launch()
        try await pair(app, server)
        var info = ThreadInfo(title: "At work", route: app.current.route, created: Date())
        (info.synced, info.queue) = (2, ["and then"])
        app.store.save(info, [0: Turn(id: "run-00001", prompt: "go", source: "", status: .running, sent: info.created)])
        for entry in [#""kind":"prompt","run":"run-00001","text":"go""#, #""kind":"running","run":"run-00001""#, #""kind":"\#(end)","text":"No.""#, #""kind":"prompt","run":"run-00002","text":"from the other""#, #""kind":"running","run":"run-00002""#] { host.add(entry) }
        host.state.withLock { ($0.exists, $0.comesAtOnce, $0.lost) = (true, true, lost) }
        app = try launch()
        app.select(info.id)
        let thread = app.current!
        thread.follow()
        try await until("everything is here") { thread.info.synced >= 5 && thread.turns.count > 1 }
        #expect(thread.turns.map(\.turn.prompt) == ["go", "from the other"] && thread.isRunning)
        // After a failure it goes back to the person who wrote it.
        #expect((thread.queue, thread.draft) == (end == "failed" ? ([], "and then") : (["and then"], "")))
        host.add(#""kind":"finished""#)
        thread.reconnect()
        // What waited, if it still does, is a run of four entries.
        try await until("all is done") { thread.info.synced >= (end == "failed" ? 6 : 10) }
        #expect(host.state.withLock { $0.posts } == (end == "failed" ? 0 : 1) && thread.queue.isEmpty && !thread.isRunning)
    }

    /// The worst case: the prompt arrived, but the phone didn't hear so.
    @Test func aLostAnswerDoesNotSendTwice() async throws {
        let host = FakeHost(), server = try await host.server(), app = try launch()
        host.state.withLock { $0.answers = false }
        try await pair(app, server)
        app.current.draft = "go"
        app.current.submit()
        try await until("answered") { !app.current.isRunning }
        #expect(app.current.turns.map(\.turn.answer) == ["Done."] && host.state.withLock { $0.posts } == 1)
    }

    @Test func aPromptThatNeverArrivedIsNotCalledUnknown() async throws {
        let host = FakeHost(), server = try await host.server(), app = try launch()
        host.state.withLock { ($0.answers, $0.arrives) = (false, false) }
        try await pair(app, server)
        app.current.draft = "go"
        app.current.submit()
        try await until("settled") { !app.current.isRunning }
        #expect(app.current.turns[0].turn.status == .failed("This wasn’t sent."))
        host.state.withLock { ($0.answers, $0.arrives) = (true, true) }
        app.current.sendAgain()
        try await until("answered") { !app.current.isRunning }
        #expect(app.current.turns.map(\.turn.answer) == ["", "Done."])
    }

    /// A host that can't be reached is told later, and the thread doesn't come back in the meantime.
    @Test func aDeletionReachesTheHostInTheEnd() async throws {
        let isThere = Shared(true), isUp = Shared(false)
        let server = try await TestServer { request in
            switch (request.method, request.path.split(separator: "/").last!) {
            case ("POST", "pair"): return .json(["version": 1, "token": "t", "device": "d"])
            case ("GET", "fleet"): return .json(["version": 1, "workers": []] as [String: Any])
            case ("DELETE", _):
                guard isUp.withLock({ $0 }) else { return .json(["error": "Not now."], status: 503) }
                isThere.withLock { $0 = false }
                return .json([:] as [String: Any])
            default:
                let thread = #"{"id":"thread-1","title":"Old","worker":"w","agent":"a","access":"ask","created":1,"updated":1,"seq":1}"#
                return .init(pieces: [Data((isThere.withLock { $0 } ? "[\(thread)]" : "[]").utf8)])
            }
        }
        var app = try launch()
        try await pair(app, server)
        await app.refresh()
        #expect(app.threads.map(\.id) == ["thread-1"])
        app.delete("thread-1")
        try await until("the host was asked") { server.requests.contains { $0.method == "DELETE" } }
        app = try launch()
        await app.refresh()
        #expect(app.threads.isEmpty && isThere.withLock { $0 })
        isUp.withLock { $0 = true }
        await app.refresh()
        #expect(app.threads.isEmpty && !isThere.withLock { $0 })
        let asked = server.requests.filter { $0.method == "DELETE" }.count
        await app.refresh()
        #expect(server.requests.filter { $0.method == "DELETE" }.count == asked)
    }

    /// Threads don't wait for the vault, and a sign-in that changed nothing isn't called a success.
    @Test func aSlowVaultAndASignInThatFails() async throws {
        let pause = Shared(Duration.seconds(20))
        let server = try await TestServer { request in
            switch (request.method, request.path.split(separator: "/").last!) {
            case ("POST", "pair"): return .json(["version": 1, "token": "t", "device": "d"])
            case ("GET", "fleet"): return .json(["version": 1, "workers": []] as [String: Any])
            case ("GET", "vault"):
                let vault = #"{"connectors":[{"name":"docs","title":"Docs","host":"docs.example","ask":"changes","state":"signIn","tools":[]}],"secrets":[]}"#
                return .init(pieces: [Data(vault.utf8)], pause: pause.withLock { $0 })
            default: return .init(pieces: [Data("[]".utf8)])
            }
        }
        let app = try launch()
        try await pair(app, server)
        let refreshing = Task { await app.refresh() }
        try await until("asked for the threads") { server.requests.contains { $0.path.hasSuffix("sessions") } }
        refreshing.cancel()

        pause.withLock { $0 = .zero }
        let host = try #require(app.connections.hosts.first), answer = try #require(ConnectorAnswer(link: URL(string: "doomspeed://connector?name=docs")!))
        await #expect(throws: Problem("Docs still asks for a sign-in.")) { try await app.connections.finishSignIn(answer, on: host) }
    }

    /// Reading what happened long ago isn't something new.
    @Test func anOldThreadStaysOld() async throws {
        let host = FakeHost(), server = try await host.server(), app = try launch()
        try await pair(app, server)
        host.state.withLock { $0.exists = true }
        for entry in [#""kind":"prompt","run":"old-01","text":"long ago""#, #""kind":"running","run":"old-01""#, #""kind":"text","text":"Yes.""#, #""kind":"finished""#] { host.add(entry) }
        await app.refresh()
        #expect(app.threads.map(\.id) == ["listed"])
        app.select("listed")
        try await until("it is read") { app.current.turns.count == 1 && !app.current.isRunning }
        #expect(app.current.info.updated == Date(timeIntervalSince1970: 1_700_000_000) && app.threads[0].updated == app.current.info.updated)
    }

    /// What another phone asked in the same thread shows up here.
    @Test func anotherPhonesPromptAppears() async throws {
        let host = FakeHost(), server = try await host.server(), app = try launch()
        try await pair(app, server)
        app.current.draft = "go"
        app.current.submit()
        try await until("answered") { !app.current.isRunning }
        for entry in [#""kind":"prompt","run":"other-01","text":"from the other""#, #""kind":"running","run":"other-01""#, #""kind":"text","text":"Yes.""#, #""kind":"finished""#] { host.add(entry) }
        try await until("it appears") { app.current.turns.count == 2 && !app.current.isRunning }
        #expect(app.current.turns[1].turn.prompt == "from the other" && app.current.turns[1].turn.answer == "Yes.")
    }

    /// The line is asked for what is missing. What came before that is on the screen and on the disk already.
    @Test func aGapLosesNothing() async throws {
        let host = FakeHost(), server = try await host.server()
        var app = try launch()
        try await pair(app, server)
        for entry in [#""kind":"prompt","run":"run-00001","text":"first""#, #""kind":"running","run":"run-00001""#, #""kind":"text","text":"Complete.""#, #""kind":"finished""#, #""kind":"title","text":"Newer""#, #""kind":"title","text":"New""#] { host.add(entry) }
        host.state.withLock { ($0.exists, $0.comesAtOnce, $0.lost) = (true, true, 5) }
        app.current.follow()
        try await until("everything arrived") { app.current.title == "New" }
        #expect(app.current.turns.map(\.turn.answer) == ["Complete."] && !app.current.isRunning)
        app = try launch()
        #expect(app.current.turns.map(\.turn.answer) == ["Complete."])
    }

    /// Turns that are put in front of the running one move it, and what still arrives has to find it.
    @Test func olderTurnsLoadWhileAnAnswerArrives() async throws {
        let host = FakeHost(), server = try await host.server()
        var app = try launch()
        try await pair(app, server)
        var info = ThreadInfo(title: "Long", route: app.current.route, created: Date())
        info.synced = 1
        app.store.save(info, Dictionary(uniqueKeysWithValues: (0..<40).map { ($0, Turn(id: "old-\($0)", prompt: "p\($0)", source: "", status: .finished, sent: info.created)) }))
        host.state.withLock { $0.exists = true }
        host.add(#""kind":"title","title":"Long""#)
        app = try launch()
        app.select(info.id)
        let thread = app.current!
        #expect(thread.turns.count == 12 && thread.hasEarlier)
        for entry in [#""kind":"prompt","run":"new-0001","text":"last""#, #""kind":"running","run":"new-0001""#, #""kind":"text","text":"One ""#] { host.add(entry) }
        try await until("an answer has begun") { thread.turns.last!.turn.answer == "One " }
        thread.loadEarlier()
        #expect(thread.turns.count == 41 && !thread.hasEarlier)
        for entry in [#""kind":"text","text":"two.""#, #""kind":"finished""#] { host.add(entry) }
        try await until("answered") { !thread.isRunning }
        #expect(thread.turns.last!.turn.answer == "One two." && thread.turns.dropLast().allSatisfy(\.turn.answer.isEmpty))
        app = try launch()
        app.current.loadEarlier()
        #expect(app.current.turns.map(\.turn) == thread.turns.map(\.turn))
    }

    @Test func typingWithoutSendingLeavesNothingOnTheHost() async throws {
        let host = FakeHost(), server = try await host.server(), app = try launch()
        try await pair(app, server)
        app.current.draft = "g"
        try await until("the agent gets ready") { host.state.withLock { $0.exists } }
        app.choose(.agent(AgentRoute(host: "elsewhere", worker: "w", agent: "a")))
        try await until("cleaned up") { host.state.withLock { $0.deleted } == 1 }
        #expect(app.current.draft == "g" && app.threads.isEmpty)
    }

    /// An agent's thread stays its own, also when its turns are far up, or on another phone.
    @Test(arguments: [false, true]) func anAgentsThreadIsKnownWithoutItsTurns(isFromAnotherPhone: Bool) async throws {
        let host = FakeHost(), server = try await host.server()
        var app = try launch()
        try await pair(app, server)
        let info = ThreadInfo(title: "Old", route: app.current.route, created: Date())
        var turns = [0: Turn(id: "run-00001", prompt: "go", source: "", status: .finished, sent: info.created)]
        for index in 1...300 { turns[index] = Turn(id: "i\(index)", prompt: "2+2", instant: InstantEngine().read("2+2")?.instant, source: "", sent: info.created) }
        app.store.save(info, isFromAnotherPhone ? [:] : turns)
        app = try launch()
        app.select(info.id)
        #expect(app.current.isBound)
        app.current.draft = "g"
        try await until("the agent gets ready") { host.state.withLock { $0.exists } }
        app.choose(.agent(AgentRoute(host: "elsewhere", worker: "w", agent: "b")))
        #expect(app.current.id != info.id)
        app.store.settle()
        #expect(try app.store.thread(info.id)?.route == info.route)
        try await Task.sleep(for: .milliseconds(100))
        #expect(host.state.withLock { $0.deleted } == 0)
    }

    @Test func anAgentsThreadIsNotHandedToAnother() async throws {
        let (_, echo) = try await provider()
        let host = FakeHost(), server = try await host.server(), app = try launch()
        try await app.connections.add(echo, key: "k")
        try await pair(app, server)
        app.current.draft = "go"
        app.current.submit()
        try await until("answered") { !app.current.isRunning }
        let first = app.current.id
        app.current.draft = "and now"
        app.choose(.model(provider: echo.id, model: "echo"))
        #expect(app.current.id != first && app.current.draft == "and now" && app.current.isEmpty)
        app.select(first)
        #expect(app.current.id == first && app.current.draft.isEmpty)
        app.delete(first)
        #expect(app.threads.isEmpty && app.current.isEmpty)
        try await until("deleted on the host") { host.state.withLock { $0.deleted } == 1 }
        #expect(try app.store.threads().isEmpty)
    }
}
