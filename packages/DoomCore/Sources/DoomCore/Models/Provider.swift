import Foundation

/// A service that has models, and which of the four ways to talk it understands.
public struct Provider: Sendable, Hashable, Codable, Identifiable {
    public enum Dialect: String, Sendable, Codable {
        /// OpenAI's older interface, which most others copy.
        case chat
        /// OpenAI's own.
        case responses
        /// Anthropic's.
        case messages
        /// Google's.
        case gemini
    }

    public var id: String
    public var name: String
    public var base: URL
    public var dialect: Dialect
    /// Where the person gets a key.
    public var keys: URL?

    public init(id: String, name: String, base: URL, dialect: Dialect = .chat, keys: URL? = nil) {
        (self.id, self.name, self.base, self.dialect, self.keys) = (id, name, base, dialect, keys)
    }

    /// Someone's own server on the same network doesn't need a key, or encryption.
    public var isCustom: Bool { id.hasPrefix("custom-") }

    /// The person's ChatGPT plan. The same service as OpenAI's, but it is signed in to and takes fewer settings.
    public static let chatGPT = Provider(id: "chatgpt", name: "ChatGPT plan", base: URL(string: "https://api.openai.com/v1")!, dialect: .responses)
    public static let openRouter = Provider(id: "openrouter", name: "OpenRouter", base: URL(string: "https://openrouter.ai/api/v1")!, keys: URL(string: "https://openrouter.ai/settings/keys"))

    /// Those with a key.
    public static let known: [Provider] = [
        Provider(id: "anthropic", name: "Anthropic", base: URL(string: "https://api.anthropic.com/v1")!, dialect: .messages, keys: URL(string: "https://platform.claude.com/settings/keys")),
        Provider(id: "openai", name: "OpenAI", base: URL(string: "https://api.openai.com/v1")!, dialect: .responses, keys: URL(string: "https://platform.openai.com/api-keys")),
        Provider(id: "google", name: "Google Gemini", base: URL(string: "https://generativelanguage.googleapis.com/v1beta")!, dialect: .gemini, keys: URL(string: "https://aistudio.google.com/apikey")),
        openRouter,
        Provider(id: "xai", name: "xAI", base: URL(string: "https://api.x.ai/v1")!, keys: URL(string: "https://console.x.ai")),
        Provider(id: "groq", name: "Groq", base: URL(string: "https://api.groq.com/openai/v1")!, keys: URL(string: "https://console.groq.com/keys")),
        Provider(id: "cerebras", name: "Cerebras", base: URL(string: "https://api.cerebras.ai/v1")!, keys: URL(string: "https://cloud.cerebras.ai")),
        Provider(id: "deepseek", name: "DeepSeek", base: URL(string: "https://api.deepseek.com/v1")!, keys: URL(string: "https://platform.deepseek.com/api_keys")),
        Provider(id: "mistral", name: "Mistral", base: URL(string: "https://api.mistral.ai/v1")!, keys: URL(string: "https://console.mistral.ai/api-keys")),
        Provider(id: "nous", name: "Nous Research", base: URL(string: "https://inference-api.nousresearch.com/v1")!, keys: URL(string: "https://portal.nousresearch.com")),
        Provider(id: "together", name: "Together", base: URL(string: "https://api.together.xyz/v1")!, keys: URL(string: "https://api.together.ai/settings/api-keys")),
        Provider(id: "fireworks", name: "Fireworks", base: URL(string: "https://api.fireworks.ai/inference/v1")!, keys: URL(string: "https://app.fireworks.ai/settings/users/api-keys")),
    ]
}

/// Whether an address may be used at all. Only a network that the person is on can do without encryption.
public enum Address {
    public static func isLocal(_ host: String) -> Bool {
        let host = host.lowercased()
        if host == "localhost" || host.hasSuffix(".local") || host == "::1" { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ $0 != nil && (0...255).contains($0!) }) else { return !host.contains(".") && !host.contains(":") && !host.isEmpty }
        switch (parts[0]!, parts[1]!) {
        case (127, _), (10, _), (192, 168), (169, 254): return true
        case (172, 16...31): return true
        // Tailscale and other networks that carry their own encryption.
        case (100, 64...127): return true
        default: return false
        }
    }

    /// Reads what a person types. Adds the scheme, and refuses an address that would send keys in the open.
    public static func read(_ text: String) throws -> URL {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix("/") { text.removeLast() }
        if !text.contains("://") {
            let host = URL(string: "https://\(text)")?.host() ?? ""
            text = (isLocal(host) ? "http://" : "https://") + text
        }
        guard let url = URL(string: text), let host = url.host(), !host.isEmpty, url.user() == nil, url.query() == nil, url.fragment() == nil,
              url.scheme == "https" || url.scheme == "http" else { throw Problem("That isn’t an address.") }
        guard url.scheme == "https" || isLocal(host) else { throw Problem("Use https. Without it, others could read your key.") }
        return url
    }
}
