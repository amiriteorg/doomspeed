import Foundation
import Testing
@testable import DoomCore

/// An event that got lost would be waited for forever.
@Suite(.timeLimit(.minutes(1))) struct Following {
    private func entry(_ seq: Int, _ text: String) -> String { #"{"seq":\#(seq),"at":\#(seq),"kind":"text","text":"\#(text)"}"# }

    /// Every connection breaks after a few entries. Nothing may be lost or come twice.
    @Test func aBadLineLosesAndRepeatsNothing() async throws {
        let server = try await TestServer { request in
            let after = Int(request.query["after"]!)!
            guard request.headers["authorization"] == "Bearer t", request.path == "/v1/sessions/thread-01/events" else { return .init(status: 404, pieces: []) }
            // An entry that was cut in half doesn't count.
            let payloads = (after + 1...after + 3).map { entry($0, "\($0) ") } + [#"{"kind":"live","seq":9,"online":true}"#]
            var reply = TestServer.Reply.events(payloads)
            reply.pieces.append(Data("data: {\"seq\":\(after + 4),\"at\":1,\"ki".utf8))
            return reply
        }
        var thread = Conversation(info: ThreadInfo(id: "thread-01", route: nil, created: Date()), turns: [Turn(id: "run-0001", prompt: "p", source: "", status: .running, sent: Date())])
        thread.info.synced = 4
        var lost = 0
        follow: for try await signals in HostClient(address: server.url, token: "t", name: "Box").follow("thread-01", after: 4) {
            for signal in signals {
                switch signal {
                case .entry(let entry): #expect(thread.apply(entry, source: "") == .applied(turn: 0))
                case .lost: lost += 1
                case .live: break
                }
                if thread.info.synced == 19 { break follow }
            }
        }
        #expect(thread.turns[0].answer == (5...19).map { "\($0) " }.joined() && lost == 4)
        #expect(server.requests.compactMap { $0.query["after"] } == ["4", "7", "10", "13", "16"])
    }

    @Test func aRemovedPhoneStopsTrying() async throws {
        let server = try await TestServer { _ in .json(["error": "This phone isn’t paired with the host, or was removed from it."], status: 401) }
        await #expect(throws: Problem("This phone isn’t paired with the host, or was removed from it.", status: 401)) {
            for try await _ in HostClient(address: server.url, token: "t", name: "Box").follow("thread-01", after: 0) {}
        }
        #expect(server.requests.count == 1)
    }

    @Test func leavingEndsTheConnection() async throws {
        let server = try await TestServer { _ in .events([#"{"kind":"live","seq":0,"online":true}"#], stays: true) }
        for try await signals in HostClient(address: server.url, token: "t", name: "Box").follow("thread-01", after: 0) {
            #expect(signals == [.live(run: nil, online: true)])
            break
        }
        try await eventually("the host hears about it") { server.hungUp == 1 }
    }

    @Test func namesDoNotChangeTheAddress() async throws {
        let server = try await TestServer { _ in .json(["path": "/", "folders": []] as [String: Any]) }
        let base = try #require(URL(string: server.url.absoluteString + "/behind/a%20proxy"))
        _ = try await HostClient(address: base, token: "t", name: "Box").folders(on: "a/b ?#ü", at: "/x&y=z +1", create: true)
        #expect(server.requests[0].path == "/behind/a%20proxy/v1/workers/a%2Fb%20%3F%23%C3%BC/folders" && server.requests[0].query == ["path": "/x&y=z +1"])
    }

    @Test func pairingLinks() {
        #expect(Pairing(link: URL(string: "doomspeed://pair?address=https%3A%2F%2Fdoom.example.com&key=abc")!) == Pairing(address: URL(string: "https://doom.example.com")!, key: "abc"))
        for bad in ["doomspeed://pair?address=http%3A%2F%2Fexample.com&key=abc", "doomspeed://pair?address=https%3A%2F%2Fa.example.com", "https://pair?address=https%3A%2F%2Fx.com&key=a", "doomspeed://run?key=a"] {
            #expect(Pairing(link: URL(string: bad)!) == nil, "\(bad)")
        }
    }

    @Test func whatASecretTravelsOver() throws {
        func risk(_ address: String) -> String? { Host(name: "studio", address: URL(string: address)!, device: "d").risk }
        #expect(risk("http://studio.local:8080")?.contains("studio") == true && risk("http://192.168.1.4") != nil)
        for safe in ["https://192.168.1.4", "https://studio.example.com", "http://127.0.0.1:8080", "http://localhost", "http://[::1]:80", "http://100.100.1.2"] { #expect(risk(safe) == nil, "\(safe)") }
    }

    /// Some servers have the project or the key in the address, and for some the last slash counts.
    @Test func aConnectorsAddress() throws {
        #expect(try Connector.address(" mcp.example.com/mcp/?project=a%20b ").absoluteString == "https://mcp.example.com/mcp/?project=a%20b")
        #expect(try Connector.address("https://mcp.example.com/mcp").absoluteString == "https://mcp.example.com/mcp")
        for bad in ["", "http://mcp.example.com/mcp", "https://me@mcp.example.com", "https://mcp.example.com/#a", "ftp://a.b"] { #expect(throws: Problem.self, "\(bad)") { try Connector.address(bad) } }
    }

    @Test func connectors() {
        #expect(ConnectorAnswer(link: URL(string: "doomspeed://connector?name=linear")!)?.problem == nil)
        #expect(ConnectorAnswer(link: URL(string: "doomspeed://connector?name=linear&problem=It+wasn%E2%80%99t%20allowed.")!)?.problem == "It wasn’t allowed.")
        #expect(ConnectorAnswer(link: URL(string: "https://connector?name=linear")!) == nil)
        for (title, name) in ["Linear": "linear-2", "My Wiki 2": "my-wiki-2", "Büro": "buro", "1Password": "t-1password", "工具": "tools", "Vault": "vault-2", String(repeating: "a", count: 90): String(repeating: "a", count: 24)] {
            #expect(Connector.name(for: title, besides: ["linear"]) == name)
        }
        for (text, name) in ["DEPLOY_TOKEN": "DEPLOY_TOKEN", "deploy token": "DEPLOY_TOKEN", "1é-key2": "E_KEY2", "工": "", String(repeating: "a", count: 90): String(repeating: "A", count: 64)] { #expect(Vault.Secret.name(for: text) == name) }
        #expect(Connector.known.allSatisfy { $0.address.scheme == "https" && Connector.name(for: $0.id, besides: []) == $0.id })
        // Who a server is, its address says. Its name is only what somebody called it.
        #expect(Connector(name: "my-code", title: "My code", host: "api.githubcopilot.com", state: .ready).known?.id == "github")
        #expect(Connector(name: "github", title: "GitHub", host: "github.example.com", state: .ready).known == nil)
    }
}

#if os(macOS)
/// The app's side of the protocol against the real coordinator and worker, with an agent that plays a recording.
/// `make swift` builds the server and says where it is.
@Suite(.enabled(if: Server.program != nil), .serialized, .timeLimit(.minutes(2))) struct WithTheRealServer {
    @Test(.timeLimit(.minutes(2))) func fromPairingToAnAnswer() async throws {
        let server = try await Server.start()
        defer { server.stop() }
        await #expect(throws: Problem.self) { try await HostClient.pair(Pairing(address: server.url, key: "wrong"), as: "Phone") }
        let (token, device) = try await HostClient.pair(Pairing(address: server.url, key: server.key), as: "Test phone")
        let host = HostClient(address: server.url, token: token, name: "Box")
        try await eventually("worker online") { ((try? await host.fleet()) ?? []).contains { $0.online } }
        let worker = try #require(try await host.fleet().first)
        #expect(worker.name == "box" && worker.agents.contains { $0.name == "Recorded" })
        #expect(try await host.folders(on: "box", at: "", create: false).folders == ["project"])

        let agent = try #require(worker.agents.first { $0.name == "Recorded" })
        let route = AgentRoute(host: "h", worker: "box", agent: agent.id, folder: "project")
        var thread = Conversation(info: ThreadInfo(route: .agent(route), created: Date()))
        try await host.open(thread.info.id, route)
        let run = ThreadInfo.newID()
        thread.turns = [Turn(id: run, prompt: "go", source: agent.name, sent: Date())]
        // Sending twice is what happens when the first answer got lost.
        for _ in 0..<2 { try await host.run(run, "go", route, in: thread.info.id) }

        var approvals = 0
        for try await signals in host.follow(thread.info.id, after: 0) {
            for case .entry(let entry) in signals {
                thread.apply(entry, source: agent.name)
                if case .request(let request) = entry.event {
                    approvals += 1
                    #expect(request.subject == "touch probe3.txt" && request.isPermission)
                    try await host.answer(request.id, with: request.options.first { $0.role == .allow }!.id, in: thread.info.id)
                }
            }
            if thread.turns[0].status.isOver { break }
        }
        let turn = thread.turns[0]
        #expect(turn.status == .finished && approvals == 1 && thread.turns.count == 1 && turn.answer == "done")
        #expect(turn.parts.contains(.decision(title: "Run this command?", subject: "touch probe3.txt", choice: "Allow once", role: .allow)) || turn.parts.contains { if case .decision = $0 { true } else { false } })
        #expect(turn.plan.map(\.status) == [.done, .active] && thread.session.models.map(\.name) == ["One", "Two"])
        #expect(turn.usage?.contextUsed == 19637)

        // Another look at the same journal gives the same thread.
        var again = Conversation(info: ThreadInfo(id: thread.info.id, route: thread.info.route, created: thread.info.created))
        for try await signals in host.follow(thread.info.id, after: 0) {
            for case .entry(let entry) in signals { again.apply(entry, source: agent.name) }
            if again.info.synced == thread.info.synced { break }
        }
        #expect(again.turns == thread.turns && again.info.title == thread.info.title)

        let state = try #require(try await host.sessions().first { $0.id == thread.info.id })
        #expect(state.run == nil && state.folder == "project" && state.seq >= thread.info.synced)
        try await host.removeDevice(device)
        await #expect(throws: Problem.self) { try await host.fleet() }
    }

    @MainActor @Test func theVault() async throws {
        let server = try await Server.start()
        defer { server.stop() }
        let connections = Connections(secrets: SecretsInMemory(), defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let host = try await connections.pair(Pairing(address: server.url, key: server.key))

        try await connections.keep("sk-1", as: "STRIPE_KEY", for: ["API.stripe.com"], on: host)
        #expect(connections.vaults[host.id]?.secrets.map(\.hosts) == [["api.stripe.com"]])
        await #expect(throws: Problem.self) { try await connections.keep("sk-1", as: "STRIPE_KEY", for: ["*.stripe.com"], on: host) }
        await #expect(throws: Problem.self) { try await connections.keep("sk-1", as: "not a name", for: ["api.stripe.com"], on: host) }

        // The host doesn't go looking in its own network.
        let inside = try await connections.connect("At home", at: "https://127.0.0.1/mcp", key: "a-key", on: host)
        #expect(inside.name == "at-home" && inside.state == .failed && inside.text == "That address is inside a private network." && inside.key == .key)
        await #expect(throws: Problem.self) { try await connections.connect("Plain", at: "http://example.com/mcp", on: host) }
        let changed = try await connections.change(inside, ask: .always, isOn: false, on: host)
        #expect(changed.ask == .always && !changed.isOn && connections.vaults[host.id]?.connectors == [changed])

        // A second phone that doesn't know of it takes nothing away.
        let second = Connections(secrets: SecretsInMemory(), defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let its = try await second.connect("At home", at: "https://127.0.0.1/other", on: second.pair(Pairing(address: server.url, key: server.key)))
        try await connections.refreshVault(of: host)
        #expect(its.name == "at-home-2" && connections.vaults[host.id]?.connectors == [changed, its])

        // Nor does a key go to another server that took the name in the meantime.
        let theirs = try #require(second.hosts.first)
        try await second.disconnect(changed, on: theirs)
        let another = try await second.connect("At home", at: "https://10.0.0.1/mcp", on: theirs)
        #expect(another.name == changed.name)
        await #expect(throws: Problem.self) { try await connections.change(changed, key: "for-the-first", on: host) }
        #expect(connections.vaults[host.id]?.connectors == [another, its] && another.key == nil)

        try await connections.disconnect(its, on: host)
        try await connections.disconnect(changed, on: host)
        try await connections.forget(secret: "STRIPE_KEY", on: host)
        try await connections.refreshVault(of: host)
        #expect(connections.vaults[host.id] == Vault())
    }
}

final class Server {
    static let program = ProcessInfo.processInfo.environment["DOOMSPEED_SERVER"]

    let url: URL, key = UUID().uuidString
    private let folder: URL
    private var processes: [Process] = []

    private init(port: UInt16) throws {
        url = URL(string: "http://127.0.0.1:\(port)")!
        folder = FileManager.default.temporaryDirectory.appending(path: "doomspeed-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder.appending(path: "work/project"), withIntermediateDirectories: true)
        let recording = URL(filePath: #filePath).appending(path: "../../../../../services/internal/agent/testdata").standardized.path
        let token = UUID().uuidString
        for (command, settings) in [
            ("serve", ["LISTEN": "127.0.0.1:\(port)", "KEY": key, "WORKER_TOKEN": token, "DATA": folder.appending(path: "data").path]),
            ("work", ["COORDINATOR": url.absoluteString, "WORKER_TOKEN": token, "NAME": "box", "ROOT": folder.appending(path: "work").path,
                      "AGENTS": "Recorded=/usr/bin/perl \(recording)/agent.pl \(recording)/acp.txt"]),
        ] {
            let process = Process()
            process.executableURL = URL(filePath: Self.program!)
            process.arguments = [command]
            process.environment = Dictionary(uniqueKeysWithValues: settings.map { ("DOOMSPEED_\($0)", $1) }).merging(["PATH": "/usr/bin:/bin", "HOME": folder.path]) { $1 }
            process.standardError = FileHandle.nullDevice
            try process.run()
            processes.append(process)
        }
    }

    static func start() async throws -> Server {
        // Below the ports that the system hands out, so that no other test gets the same one.
        let server = try Server(port: .random(in: 42_000...48_000))
        try await eventually("server up") { [url = server.url] in (try? await URLSession.shared.data(from: url.appending(path: "health"))) != nil }
        return server
    }

    func stop() {
        for process in processes { process.terminate(); process.waitUntilExit() }
        try? FileManager.default.removeItem(at: folder)
    }
}
#endif
