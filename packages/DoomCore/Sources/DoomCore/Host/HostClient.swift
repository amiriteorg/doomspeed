import Foundation

/// Talks to a coordinator.
public final class HostClient: Sendable {
    public let name: String
    private let address: URL
    private let token: String
    private let http = HTTP()

    public init(address: URL, token: String, name: String) { (self.address, self.token, self.name) = (address, token, name) }

    public func close() { http.close() }

    // MARK: Pairing

    /// Trades the host's key for a token that is only this phone's.
    public static func pair(_ pairing: Pairing, as phone: String) async throws -> (token: String, device: String) {
        struct Answer: Decodable { let version: Int; let token, device: String }
        let answer: Answer = try await HostClient(address: pairing.address, token: "", name: pairing.address.host() ?? "The host")
            .send("POST", ["v1", "pair"], ["key": pairing.key, "name": phone])
        guard answer.version == 1 else { throw Problem("This host is newer than the app. Update doomspeed.") }
        return (answer.token, answer.device)
    }

    // MARK: What there is

    public func fleet() async throws -> [Worker] {
        struct Answer: Decodable { let version: Int; let workers: [Worker] }
        let answer: Answer = try await send("GET", ["v1", "fleet"])
        return answer.workers
    }

    public func sessions() async throws -> [HostSession] { try await send("GET", ["v1", "sessions"]) }
    public func devices() async throws -> [PairedDevice] { try await send("GET", ["v1", "devices"]) }
    public func removeDevice(_ id: String) async throws { try await tell("DELETE", ["v1", "devices", id]) }

    public func folders(on worker: String, at path: String, create: Bool = false) async throws -> Folders {
        try await send(create ? "POST" : "GET", ["v1", "workers", worker, "folders"], query: ["path": path])
    }

    // MARK: Threads

    /// Creates the thread on the host, or gets its agent ready again.
    @discardableResult
    public func open(_ session: String, _ route: AgentRoute) async throws -> HostSession {
        try await send("PUT", ["v1", "sessions", session], [
            "worker": route.worker, "agent": route.agent, "folder": route.folder ?? "", "model": route.model ?? "", "access": route.access.rawValue,
        ])
    }

    public func change(_ session: String, model: String? = nil, access: Access? = nil, title: String? = nil) async throws {
        try await tell("PATCH", ["v1", "sessions", session], ["model": model ?? "", "access": access?.rawValue ?? "", "title": title ?? ""])
    }

    public func delete(_ session: String) async throws { try await tell("DELETE", ["v1", "sessions", session]) }

    /// Safe to repeat: the host starts a run with the same id only once. The model and the access go with the prompt,
    /// because opening a thread that is there already doesn't change them.
    public func run(_ id: String, _ prompt: String, _ route: AgentRoute, in session: String) async throws {
        let _: HostSession = try await send("POST", ["v1", "sessions", session, "runs"], [
            "id": id, "prompt": prompt, "model": route.model ?? "", "access": route.access.rawValue,
        ])
    }

    public func cancel(_ session: String) async throws { try await tell("POST", ["v1", "sessions", session, "cancel"]) }

    /// `secret` is what was typed, if the request is for that. The host keeps it, and only its vault.
    public func answer(_ request: String, with option: String, secret: String? = nil, in session: String) async throws {
        try await tell("POST", ["v1", "sessions", session, "answer"], ["request": request, "option": option, "secret": secret ?? ""])
    }

    // MARK: The vault

    public func vault() async throws -> Vault { try await send("GET", ["v1", "vault"]) }
    public func eraseVault() async throws { try await tell("DELETE", ["v1", "vault"]) }

    public func keep(_ secret: String, as name: String, for hosts: [String]) async throws {
        struct Body: Encodable { let value: String; let hosts: [String] }
        try await tell("PUT", ["v1", "vault", "secrets", name], Body(value: secret, hosts: hosts))
    }

    public func forget(secret name: String) async throws { try await tell("DELETE", ["v1", "vault", "secrets", name]) }

    /// Answers when the host has asked the server for its tools.
    public func connect(_ name: String, title: String, address: String, key: String? = nil) async throws -> Connector {
        try await send("PUT", ["v1", "connectors", name], ["title": title, "url": address, "key": key ?? ""])
    }

    /// Without any change, the host tries again if the connector didn't work.
    public func change(_ connector: Connector, title: String? = nil, ask: Connector.Ask? = nil, isOn: Bool? = nil, key: String? = nil) async throws -> Connector {
        struct Body: Encodable { let title, ask, key: String?; let off: Bool?; let host: String }
        return try await send("PATCH", ["v1", "connectors", connector.name], Body(title: title, ask: ask?.rawValue, key: key, off: isOn.map { !$0 }, host: connector.host))
    }

    public func disconnect(_ name: String) async throws { try await tell("DELETE", ["v1", "connectors", name]) }

    /// The page on which the person lets the host in. It ends with a `ConnectorAnswer`.
    public func signIn(connector name: String) async throws -> URL {
        struct Answer: Decodable { let page: URL }
        let answer: Answer = try await send("POST", ["v1", "connectors", name, "signin"], ["address": address.absoluteString])
        guard answer.page.scheme == "https" || Address.isLocal(answer.page.host() ?? "") else { throw Problem("The sign-in page isn’t encrypted.") }
        return answer.page
    }

    // MARK: Accounts of agents

    public func accounts(on worker: String) async throws -> [AgentAccount] { try await send("GET", ["v1", "workers", worker, "accounts"]) }
    public func signIn(to agent: String, on worker: String) async throws -> AgentSignIn { try await send("POST", ["v1", "workers", worker, "accounts", agent]) }
    public func signOut(of agent: String, on worker: String) async throws { try await tell("DELETE", ["v1", "workers", worker, "accounts", agent]) }
    public func enter(_ code: String, for signIn: String) async throws { try await tell("POST", ["v1", "signins", signIn], ["code": code]) }
    public func giveUp(_ signIn: String) async throws { try await tell("DELETE", ["v1", "signins", signIn]) }

    /// Says how a sign-in is going until it is done or has failed. The app may have to follow it again after the person
    /// was on the provider's page.
    public func follow(signIn: String) -> AsyncThrowingStream<AgentSignIn, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await stream(["v1", "signins", signIn], silence: 60) { payloads in
                        for payload in payloads { try continuation.yield(JSONDecoder().decode(AgentSignIn.self, from: payload)) }
                    }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: Events

    public enum Signal: Sendable, Equatable {
        case entry(Entry)
        /// Everything that is stored has arrived. `run` is the one that isn't over.
        case live(run: String?, online: Bool)
        /// The line is gone. What happens on the host is unknown until the next `live`.
        case lost(Problem)
    }

    /// Follows a thread over as many connections as it takes, and goes on after the last entry each time.
    ///
    /// Throws only if trying again can't help: the phone was removed from the host, or the thread is gone. Ending the
    /// loop over the signals ends the connection.
    public func follow(_ session: String, after start: UInt64) -> Arrivals<Signal> {
        Arrivals { [self] arrivals in
            var last = start, wait = Self.shortest
            while true {
                var wasLive = false
                do {
                    try await stream(["v1", "sessions", session, "events"], query: ["after": String(last)], silence: 45) { payloads in
                        let signals = try payloads.map(Self.read)
                        for signal in signals {
                            switch signal {
                            case .entry(let entry): last = max(last, entry.seq)
                            case .live: wasLive = true
                            case .lost: break
                            }
                        }
                        arrivals.add(signals)
                    }
                    // The host never ends the stream of a thread by itself.
                    throw Problem("The connection to \(name) was lost.", code: "lost")
                } catch let problem as Problem {
                    if let status = problem.status, [401, 403, 404, 410].contains(status) { throw problem }
                    arrivals.add([.lost(problem)])
                } catch let end as CancellationError {
                    throw end
                } catch {
                    arrivals.add([.lost(Problem("\(name) said something that this app doesn’t understand.", code: "unreadable"))])
                }
                // A line that worked is tried again at once. One that doesn't is given more and more time.
                wait = wasLive ? Self.shortest : min(wait * 2, Self.longest)
                try await Task.sleep(for: wait)
            }
        }
    }

    static let shortest = Duration.milliseconds(200), longest = Duration.seconds(10)

    private static func read(_ data: Data) throws -> Signal {
        struct Live: Decodable { let kind: String; let run: String?; let online: Bool? }
        if let live = try? JSONDecoder().decode(Live.self, from: data), live.kind == "live" { return .live(run: live.run, online: live.online ?? false) }
        return try .entry(JSONDecoder().decode(Entry.self, from: data))
    }

    // MARK: Requests

    private func request(_ method: String, _ path: [String], query: [String: String] = [:]) -> URLRequest {
        // Names of workers may have any character.
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/")
        var parts = URLComponents(url: address, resolvingAgainstBaseURL: false)!
        parts.percentEncodedPath += path.map { "/" + ($0.addingPercentEncoding(withAllowedCharacters: allowed) ?? "") }.joined()
        if !query.isEmpty { parts.percentEncodedQuery = String(decoding: OAuth.form(query), as: UTF8.self) }
        var request = URLRequest(url: parts.url!, timeoutInterval: 30)
        request.httpMethod = method
        if !token.isEmpty { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return request
    }

    private func problem(_ status: Int, _ data: Data) -> Problem {
        Problem(JSON(data: data)?["error"].string ?? ([502, 503, 504].contains(status) ? "\(name) isn’t running." : "\(name) answered with error \(status)."), status: status)
    }

    private func answer(_ method: String, _ path: [String], _ body: (any Encodable)?, _ query: [String: String]) async throws -> Data {
        var request = request(method, path, query: query)
        if let body {
            request.httpBody = try JSONEncoder().encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, status) = try await http.load(request, from: name)
        guard (200..<300).contains(status) else { throw problem(status, data) }
        return data
    }

    private func send<T: Decodable>(_ method: String, _ path: [String], _ body: (any Encodable)? = nil, query: [String: String] = [:]) async throws -> T {
        let data = try await answer(method, path, body, query)
        do { return try JSONDecoder().decode(T.self, from: data) } catch { throw Problem("\(name) isn’t a doomspeed host, or a newer one than this app knows.") }
    }

    private func tell(_ method: String, _ path: [String], _ body: (any Encodable)? = nil) async throws { _ = try await answer(method, path, body, [:]) }

    /// `silence` is how long nothing may arrive. The host sends an empty line more often than that.
    private func stream(_ path: [String], query: [String: String] = [:], silence: TimeInterval, onPayloads: ([Data]) throws -> Void) async throws {
        var request = request("GET", path, query: query)
        request.timeoutInterval = silence
        try await http.stream(request, from: name, refused: problem, onPayloads: onPayloads)
    }
}
