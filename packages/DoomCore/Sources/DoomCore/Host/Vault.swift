import Foundation

// What a host keeps for its agents. A phone can put values in and take them out of use, but never read one.

public struct Vault: Sendable, Equatable, Codable {
    /// It was made with another host key. Nobody can open it now, only erase it.
    public var locked: Bool?
    public var connectors: [Connector]
    public var secrets: [Secret]

    public init(locked: Bool? = nil, connectors: [Connector] = [], secrets: [Secret] = []) { (self.locked, self.connectors, self.secrets) = (locked, connectors, secrets) }

    public struct Secret: Sendable, Hashable, Codable, Identifiable {
        public var name: String
        /// The only hosts that it is sent to.
        public var hosts: [String]
        public var created: Int64
        public var used: Int64?
        public var id: String { name }

        public init(name: String, hosts: [String], created: Int64, used: Int64? = nil) { (self.name, self.hosts, self.created, self.used) = (name, hosts, created, used) }

        /// What somebody types, the way that agents write it: "deploy token" becomes DEPLOY_TOKEN.
        public static func name(for text: String) -> String {
            let plain = text.folding(options: .diacriticInsensitive, locale: nil).uppercased().unicodeScalars.map { ("A"..."Z").contains($0) || ("0"..."9").contains($0) ? String($0) : "_" }.joined()
            return String(plain.drop { !$0.isLetter }.prefix(64))
        }
    }
}

/// An MCP server whose tools the agents of a host may use.
public struct Connector: Sendable, Hashable, Codable, Identifiable {
    public enum Ask: String, Sendable, Codable, CaseIterable { case changes, always, never }
    public enum State: String, Sendable, Codable {
        case ready, signIn, failed
        public init(from decoder: any Decoder) throws { self = try State(rawValue: decoder.singleValueContainer().decode(String.self)) ?? .failed }
    }
    public enum Key: String, Sendable, Codable { case key, account }
    public struct Tool: Sendable, Hashable, Codable, Identifiable {
        public var name: String
        public var title: String?
        /// Changes nothing, says the server.
        public var reads: Bool?
        public var id: String { name }

        public init(name: String, title: String? = nil, reads: Bool? = nil) { (self.name, self.title, self.reads) = (name, title, reads) }
    }

    public var name: String
    public var title: String
    public var host: String
    public var ask: Ask
    public var off: Bool?
    public var state: State
    public var text: String?
    public var key: Key?
    public var tools: [Tool]
    public var id: String { name }

    public init(name: String, title: String, host: String, ask: Ask = .changes, off: Bool? = nil, state: State, text: String? = nil, key: Key? = nil, tools: [Tool] = []) {
        (self.name, self.title, self.host, self.ask, self.off, self.state, self.text, self.key, self.tools) = (name, title, host, ask, off, state, text, key, tools)
    }

    public var isOn: Bool { off != true }

    /// A server that is known by name. How each one lets people in was tried on 1 January 2027.
    public struct Known: Sendable, Hashable, Identifiable {
        public enum Entry: Sendable, Hashable { case open, signIn, key(URL) }
        public let id, title: String
        public let address: URL
        public let entry: Entry

        init(_ id: String, _ title: String, _ address: String, _ entry: Entry = .signIn) { (self.id, self.title, self.address, self.entry) = (id, title, URL(string: address)!, entry) }
    }

    public static let known = [
        Known("atlassian", "Atlassian", "https://mcp.atlassian.com/v1/mcp"),
        Known("cloudflare", "Cloudflare", "https://mcp.cloudflare.com/mcp"),
        Known("context7", "Context7", "https://mcp.context7.com/mcp", .open),
        Known("deepwiki", "DeepWiki", "https://mcp.deepwiki.com/mcp", .open),
        Known("exa", "Exa", "https://mcp.exa.ai/mcp", .open),
        Known("github", "GitHub", "https://api.githubcopilot.com/mcp/", .key(URL(string: "https://github.com/settings/personal-access-tokens/new")!)),
        Known("huggingface", "Hugging Face", "https://huggingface.co/mcp", .open),
        Known("linear", "Linear", "https://mcp.linear.app/mcp"),
        Known("notion", "Notion", "https://mcp.notion.com/mcp"),
        Known("posthog", "PostHog", "https://mcp.posthog.com/mcp"),
        Known("sentry", "Sentry", "https://mcp.sentry.dev/mcp"),
        Known("stripe", "Stripe", "https://mcp.stripe.com"),
        Known("supabase", "Supabase", "https://mcp.supabase.com/mcp"),
        Known("vercel", "Vercel", "https://mcp.vercel.com"),
    ]

    /// Told by its address. Anybody can call a server "GitHub".
    public var known: Known? { Self.known.first { $0.address.host() == host } }

    /// Reads what a person types. All of it counts: some servers have the project or the key in the address.
    public static func address(_ text: String) throws -> URL {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: text.contains("://") ? text : "https://\(text)"), url.scheme == "https", url.host()?.isEmpty == false, url.user() == nil, url.fragment() == nil else {
            throw Problem("The address must look like https://example.com/mcp.")
        }
        return url
    }

    /// The name that its tools get, from what a person calls it. Other names are taken.
    public static func name(for title: String, besides taken: [String]) -> String {
        let plain = title.lowercased().folding(options: .diacriticInsensitive, locale: nil)
        var name = plain.unicodeScalars.map { ("a"..."z").contains($0) || ("0"..."9").contains($0) ? String($0) : "-" }.joined()
        while name.contains("--") { name = name.replacingOccurrences(of: "--", with: "-") }
        name = String(name.trimmingCharacters(in: CharacterSet(charactersIn: "-")).prefix(24))
        if name.first?.isLetter != true { name = name.isEmpty ? "tools" : "t-\(name)" }
        let taken = taken + ["vault"]
        guard taken.contains(name) else { return name }
        return (2...).lazy.map { "\(name)-\($0)" }.first { !taken.contains($0) }!
    }
}

/// What a host's sign-in page says when it comes back to the app: `doomspeed://connector?name=…&problem=…`.
public struct ConnectorAnswer: Sendable, Equatable {
    public var name: String
    public var problem: String?

    public init?(link: URL) {
        guard link.scheme == "doomspeed", link.host() == "connector", var parts = URLComponents(url: link, resolvingAgainstBaseURL: false) else { return nil }
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%20") // which is how the web writes a space
        guard let items = parts.queryItems, let name = items.first(where: { $0.name == "name" })?.value else { return nil }
        self.name = name
        problem = items.first { $0.name == "problem" }?.value
    }
}
