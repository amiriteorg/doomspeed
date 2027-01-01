import Foundation
import Observation

/// The providers, accounts and hosts that this phone is connected to. What is secret about them is in the Keychain,
/// the rest in settings.
@MainActor @Observable
public final class Connections {
    /// What a host said about its workers, and whether it can be reached now.
    public struct Fleet: Equatable, Sendable {
        public var workers: [Worker] = []
        public var problem: Problem?
        public var isLoading = false
    }

    public private(set) var providers: [Provider]
    public private(set) var hosts: [Host]
    /// The models of each provider as they were last listed.
    public private(set) var models: [String: [Model]]
    public private(set) var fleets: [String: Fleet] = [:]
    /// What each host keeps for its agents, as it last said.
    public private(set) var vaults: [String: Vault] = [:]
    public private(set) var chatGPTAccount: ChatGPT.Account?

    @ObservationIgnored public let chatGPT: ChatGPT
    @ObservationIgnored public let client = ModelClient()
    @ObservationIgnored private let secrets: any Secrets
    @ObservationIgnored private let defaults: UserDefaults
    /// How a host lists this phone.
    @ObservationIgnored private let phone: String
    @ObservationIgnored private var clients: [String: HostClient] = [:]
    @ObservationIgnored private var listed: [String: Date] = [:]

    public init(secrets: any Secrets = Keychain(), defaults: UserDefaults = .standard, phone: String = "iPhone", chatGPT: ChatGPT? = nil) {
        self.secrets = secrets
        self.defaults = defaults
        self.phone = phone
        self.chatGPT = chatGPT ?? ChatGPT(secrets: secrets)
        providers = defaults.value([Provider].self, "providers") ?? []
        hosts = defaults.value([Host].self, "hosts") ?? []
        models = defaults.value([String: [Model]].self, "models") ?? [:]
        chatGPTAccount = self.chatGPT.account
    }

    public var isEmpty: Bool { providers.isEmpty && hosts.isEmpty }
    public func provider(_ id: String) -> Provider? { providers.first { $0.id == id } }
    public func host(_ id: String) -> Host? { hosts.first { $0.id == id } }

    public func agent(_ route: AgentRoute) -> Agent? { fleets[route.host]?.workers.first { $0.name == route.worker }?.agents.first { $0.id == route.agent } }

    /// A model by its id, or the one to start with.
    public func model(_ id: String?, of provider: Provider) -> Model? {
        let known = models[provider.id] ?? []
        if let id { return known.first { $0.id == id } ?? Model(id: id, name: id) }
        return known.first { $0.id == "claude-opus-5-5" } ?? known.first
    }

    // MARK: Providers

    /// Tries the key before it is kept.
    public func add(_ provider: Provider, key: String) async throws {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let found = try await client.models(of: provider, key: key.isEmpty ? nil : key)
        try secrets.write(key.isEmpty ? nil : Data(key.utf8), "key.\(provider.id)")
        keep(provider, found)
    }

    public func remove(_ provider: Provider) async throws {
        if provider == .chatGPT {
            defer { chatGPTAccount = chatGPT.account }
            providers.removeAll { $0.id == provider.id }
            defaults.set(value: providers, "providers")
            try await chatGPT.signOut()
        } else {
            try secrets.write(nil, "key.\(provider.id)")
            providers.removeAll { $0.id == provider.id }
            defaults.set(value: providers, "providers")
        }
        models[provider.id] = nil
        defaults.set(value: models, "models")
    }

    private func keep(_ provider: Provider, _ found: [Model]) {
        if let index = providers.firstIndex(where: { $0.id == provider.id }) { providers[index] = provider } else { providers.append(provider) }
        models[provider.id] = found
        listed[provider.id] = Date()
        defaults.set(value: providers, "providers")
        defaults.set(value: models, "models")
    }

    /// Called when the person came back from ChatGPT's page.
    public func finishChatGPT(_ attempt: ChatGPT.Attempt, with answer: [String: String]) async throws {
        chatGPTAccount = try await chatGPT.finish(attempt, with: answer)
        keep(.chatGPT, try await client.models(of: .chatGPT, key: chatGPT.token()))
    }

    /// What proves to a provider who is asking. `refused` is a token that it just didn't accept.
    public func key(for provider: Provider, after refused: String? = nil) async throws -> String? {
        if provider == .chatGPT {
            defer { chatGPTAccount = chatGPT.account }
            return try await chatGPT.token(after: refused)
        }
        return secrets.text("key.\(provider.id)")
    }

    /// Asks a provider for its models again if that was long ago. This also opens the connection for the next prompt.
    public func warmUp(_ id: String) async {
        guard let provider = provider(id), listed[id].map({ $0.timeIntervalSinceNow < -600 }) ?? true else { return }
        listed[id] = Date()
        if let key = try? await key(for: provider), let found = try? await client.models(of: provider, key: key), found != models[id] {
            models[id] = found
            defaults.set(value: models, "models")
        }
    }

    // MARK: Hosts

    public func client(for id: String) -> HostClient? { host(id).flatMap { client(for: $0) } }

    public func client(for host: Host) -> HostClient? {
        if let known = clients[host.id] { return known }
        guard let token = secrets.text(host.secret) else { return nil }
        let new = HostClient(address: host.address, token: token, name: host.name)
        clients[host.id] = new
        return new
    }

    @discardableResult
    public func pair(_ pairing: Pairing) async throws -> Host {
        let (token, device) = try await HostClient.pair(pairing, as: phone)
        // Pairing again replaces the old token.
        let old = hosts.first { $0.address == pairing.address }
        let host = Host(id: old?.id ?? UUID().uuidString, name: old?.name ?? pairing.address.host() ?? "Host", address: pairing.address, device: device)
        try secrets.write(Data(token.utf8), host.secret)
        clients[host.id]?.close()
        clients[host.id] = nil
        hosts.removeAll { $0.id == host.id }
        hosts.append(host)
        defaults.set(value: hosts, "hosts")
        await refresh(host)
        return host
    }

    public func rename(_ host: Host, to name: String) {
        guard let index = hosts.firstIndex(where: { $0.id == host.id }), !name.isEmpty else { return }
        hosts[index].name = name
        clients[host.id] = nil
        defaults.set(value: hosts, "hosts")
    }

    /// Forgets the host here even if it can't be told. Then its list still has this phone, and the caller says so.
    public func unpair(_ host: Host) async throws {
        let client = client(for: host)
        hosts.removeAll { $0.id == host.id }
        fleets[host.id] = nil
        vaults[host.id] = nil
        clients[host.id] = nil
        defaults.set(value: hosts, "hosts")
        try secrets.write(nil, host.secret)
        try await client?.removeDevice(host.device)
    }

    public func refresh(_ host: Host) async {
        guard let client = client(for: host) else {
            fleets[host.id] = Fleet(problem: Problem("Pair with this host again."))
            return
        }
        fleets[host.id, default: Fleet()].isLoading = true
        do { fleets[host.id] = Fleet(workers: try await client.fleet()) } catch let problem as Problem {
            fleets[host.id] = Fleet(workers: fleets[host.id]?.workers ?? [], problem: problem)
        } catch { fleets[host.id]?.isLoading = false }
    }

    /// Everything about the hosts, at the same time.
    public func refreshHosts() async {
        await withTaskGroup(of: Void.self) { group in
            for host in hosts {
                group.addTask { await self.refresh(host) }
                group.addTask { try? await self.refreshVault(of: host) }
            }
        }
    }

    // MARK: The vaults of hosts

    public func refreshVault(of host: Host) async throws { vaults[host.id] = try await known(host).vault() }

    private func known(_ host: Host) throws -> HostClient {
        guard let client = client(for: host) else { throw Problem("Pair with this host again.") }
        return client
    }

    /// Adds a connector, which then says whether it wants a sign-in.
    public func connect(_ title: String, at address: String, key: String? = nil, on host: Host) async throws -> Connector {
        func add() async throws -> Connector {
            let name = Connector.name(for: title, besides: vaults[host.id]?.connectors.map(\.name) ?? [])
            return try await keep(known(host).connect(name, title: title, address: address, key: key), on: host)
        }
        do { return try await add() } catch let problem as Problem where problem.status == 409 {
            // Another phone took the name in the meantime.
            try await refreshVault(of: host)
            return try await add()
        }
    }

    @discardableResult
    public func change(_ connector: Connector, ask: Connector.Ask? = nil, isOn: Bool? = nil, key: String? = nil, on host: Host) async throws -> Connector {
        do { return try await keep(known(host).change(connector, ask: ask, isOn: isOn, key: key), on: host) } catch let problem as Problem where problem.status == 409 {
            // Another phone gave the name to another server.
            try await refreshVault(of: host)
            throw problem
        }
    }

    private func keep(_ connector: Connector, on host: Host) -> Connector {
        var vault = vaults[host.id] ?? Vault()
        vault.connectors.removeAll { $0.name == connector.name }
        vault.connectors.append(connector)
        vault.connectors.sort { $0.name < $1.name }
        vaults[host.id] = vault
        return connector
    }

    public func disconnect(_ connector: Connector, on host: Host) async throws {
        try await known(host).disconnect(connector.name)
        vaults[host.id]?.connectors.removeAll { $0.name == connector.name }
    }

    public func signInPage(for connector: Connector, on host: Host) async throws -> URL { try await known(host).signIn(connector: connector.name) }

    /// Called when the person came back from the page.
    public func finishSignIn(_ answer: ConnectorAnswer, on host: Host) async throws {
        try await refreshVault(of: host)
        if let problem = answer.problem { throw Problem(problem) }
        if let connector = vaults[host.id]?.connectors.first(where: { $0.name == answer.name }), connector.state == .signIn { throw Problem("\(connector.title) still asks for a sign-in.") }
    }

    public func keep(_ secret: String, as name: String, for hosts: [String], on host: Host) async throws {
        try await known(host).keep(secret, as: name, for: hosts)
        try await refreshVault(of: host)
    }

    public func forget(secret name: String, on host: Host) async throws {
        try await known(host).forget(secret: name)
        vaults[host.id]?.secrets.removeAll { $0.name == name }
    }

    public func eraseVault(of host: Host) async throws {
        try await known(host).eraseVault()
        vaults[host.id] = Vault()
    }
}

extension UserDefaults {
    func value<T: Decodable>(_ type: T.Type, _ key: String) -> T? { data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) } }
    func set(value: some Encodable, _ key: String) { set(try? JSONEncoder().encode(value), forKey: key) }
}
