import Foundation

// What a host says about itself. protocol/README.md has the whole list.

/// A host that this phone is paired with. Its token is in the Keychain.
public struct Host: Sendable, Hashable, Codable, Identifiable {
    public let id: String
    public var name: String
    public var address: URL
    /// What the host calls this phone.
    public var device: String

    public init(id: String = UUID().uuidString, name: String, address: URL, device: String) {
        (self.id, self.name, self.address, self.device) = (id, name, address, device)
    }

    public var secret: String { "host.\(id)" }

    /// What somebody has to know before they type a secret for it. A host at home can do without encryption, but then the
    /// secret travels in the open. Nothing leaves this computer for 127.0.0.1, and Tailscale encrypts by itself.
    public var risk: String? {
        let to = address.host() ?? "", parts = to.split(separator: ".").map { Int($0) }
        let isSafe = address.scheme == "https" || to == "localhost" || to.contains("::1") || parts.count == 4 && (parts[0] == 127 || parts[0] == 100 && (64...127).contains(parts[1] ?? 0))
        return isSafe ? nil : "The way to \(name) isn’t encrypted. Others in its network can read what you send."
    }
}

public struct Agent: Sendable, Hashable, Codable, Identifiable {
    public var id: String
    public var name: String
    /// Whether the access setting changes anything for this agent.
    public var asks: Bool
    /// Whether its own sign-in can be started from here.
    public var signsIn: Bool?

    public init(id: String, name: String, asks: Bool = true, signsIn: Bool? = nil) { (self.id, self.name, self.asks, self.signsIn) = (id, name, asks, signsIn) }
}

public struct Worker: Sendable, Hashable, Codable, Identifiable {
    public var name: String
    public var system: String
    public var root: String
    public var agents: [Agent]
    public var online: Bool
    public var running: Int
    public var id: String { name }

    public init(name: String, system: String, root: String, agents: [Agent], online: Bool, running: Int = 0) {
        (self.name, self.system, self.root, self.agents, self.online, self.running) = (name, system, root, agents, online, running)
    }
}

public struct HostSession: Sendable, Equatable, Decodable, Identifiable {
    public var id: String
    public var worker: String
    public var agent: String
    public var folder: String?
    public var model: String?
    public var access: Access
    public var title: String?
    public var created: Int64
    public var updated: Int64
    public var seq: UInt64
    public var run: String?
    public var waiting: [Approval]?
}

public struct AgentAccount: Sendable, Hashable, Decodable, Identifiable {
    public enum State: String, Sendable, Decodable { case `in`, out, unknown }
    public var agent: String
    public var state: State
    public var who: String?
    public var id: String { agent }
}

/// An agent's own sign-in on a worker while it is going on.
public struct AgentSignIn: Sendable, Equatable, Decodable, Identifiable {
    public enum State: String, Sendable, Decodable { case starting, open, done, failed }
    public var id: String
    public var agent: String
    public var state: State
    public var url: String?
    /// To be entered on the provider's page.
    public var code: String?
    /// The provider's page shows a code that has to come back.
    public var asks: Bool?
    public var text: String?
}

public struct Folders: Sendable, Equatable, Decodable {
    public var path: String
    public var folders: [String]
}

public struct PairedDevice: Sendable, Equatable, Decodable, Identifiable {
    public var id: String
    public var name: String
    public var created: Int64
    public var used: Int64
}

/// What is needed to pair, from a link or a code on a screen.
public struct Pairing: Sendable, Equatable {
    public var address: URL
    public var key: String

    /// Reads `doomspeed://pair?address=…&key=…`.
    public init?(link: URL) {
        guard link.scheme == "doomspeed", link.host() == "pair", let items = URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems,
              let address = items.first(where: { $0.name == "address" })?.value.flatMap({ try? Address.read($0) }),
              let key = items.first(where: { $0.name == "key" })?.value, !key.isEmpty else { return nil }
        self.init(address: address, key: key)
    }

    public init(address: URL, key: String) { (self.address, self.key) = (address, key) }
}
