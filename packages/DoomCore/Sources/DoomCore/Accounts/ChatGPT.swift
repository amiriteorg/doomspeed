import Foundation

/// Signs in to ChatGPT and keeps the sign-in fresh, the way OpenAI describes it for open-source apps:
/// https://developers.openai.com/siwc/token-sharing-open-source
public actor ChatGPT {
    public struct Account: Codable, Equatable, Sendable {
        public var email: String?
        var subject: String
        /// This installation's own registration.
        var client: String
        var identity: String
        var access: String
        var refresh: String?
        var expires: Date
    }

    /// One attempt to sign in, from the page to the answer.
    public struct Attempt: Sendable {
        public let page: URL
        let client: String?
        let subject: String?
        let state, nonce, verifier: String
        let callback: URL
    }

    private let secrets: any Secrets
    private let issuer: URL
    private let http = HTTP()
    private var refreshing: Task<Account, any Error>?

    static let resource = "https://api.openai.com/v1"
    static let scope = "chatgpt.tokens.use.direct"
    public static let usagePage = URL(string: "https://chatgpt.com/settings/usage")!
    public static let callbackPath = "/auth/callback"

    public init(secrets: any Secrets, issuer: URL = URL(string: "https://auth.openai.com")!) {
        self.secrets = secrets
        self.issuer = issuer
    }

    public nonisolated var account: Account? { secrets.read("chatgpt").flatMap { try? JSONDecoder().decode(Account.self, from: $0) } }

    private func save(_ account: Account?) throws { try secrets.write(account.map { try JSONEncoder().encode($0) }, "chatgpt") }

    /// OpenAI wants to tell installations apart. The name says nothing about the phone or its owner.
    private func installation() throws -> String {
        if let known = secrets.text("installation") { return known }
        let new = "urn:uuid:\(UUID().uuidString.lowercased())"
        try secrets.write(Data(new.utf8), "installation")
        return new
    }

    public func begin(callback: URL) throws -> Attempt {
        let known = account
        let state = OAuth.random(), nonce = OAuth.random(), verifier = OAuth.random()
        var page = URLComponents(url: issuer.appending(path: "api/accounts/authorize"), resolvingAgainstBaseURL: false)!
        var items = [
            "client_id": known?.client ?? "dynamic_agent_client", "ext_agent_host_id": try installation(), "response_type": "code", "redirect_uri": callback.absoluteString,
            "scope": "openid profile email offline_access resource.invoke \(Self.scope)", "resource": Self.resource, "state": state, "nonce": nonce,
            "code_challenge_method": "S256", "code_challenge": OAuth.challenge(for: verifier),
        ]
        if let known {
            items["id_token_hint"] = known.identity
            items["login_hint"] = known.email
        } else {
            items["agent_name_hint"] = "doomspeed"
        }
        page.percentEncodedQuery = String(decoding: OAuth.form(items), as: UTF8.self)
        return Attempt(page: page.url!, client: known?.client, subject: known?.subject, state: state, nonce: nonce, verifier: verifier, callback: callback)
    }

    @discardableResult
    public func finish(_ attempt: Attempt, with answer: [String: String]) async throws -> Account {
        guard answer["state"] == attempt.state else { throw Problem("The sign-in was refused: the answer belongs to another one.") }
        if let error = answer["error"] {
            throw error == "access_denied" ? Problem("ChatGPT didn’t give doomspeed access.", code: error) : Problem(answer["error_description"] ?? "ChatGPT refused the sign-in (\(error)).", code: error)
        }
        // The first sign-in registers this installation. Later ones have to come back with the same registration.
        guard let client = attempt.client ?? answer["client_id"], client != "dynamic_agent_client", answer["client_id"].map({ $0 == client }) ?? true, let code = answer["code"] else {
            throw Problem("The sign-in wasn’t completed. Try again.")
        }
        let reply = try await token([
            "grant_type": "authorization_code", "client_id": client, "code": code, "code_verifier": attempt.verifier,
            "redirect_uri": attempt.callback.absoluteString, "resource": Self.resource,
        ])
        let (keys, _) = try await http.load(URLRequest(url: issuer.appending(path: ".well-known/jwks.json"), timeoutInterval: 20), from: "ChatGPT")
        guard let identity = reply["id_token"].string, let access = reply["access_token"].string, let known = JSON(data: keys) else { throw Problem("ChatGPT’s answer to the sign-in was incomplete.") }
        let token = try IdentityToken(identity, keys: known, issuer: issuer.absoluteString, audience: client, nonce: attempt.nonce)
        guard let subject = token.claims["sub"].string, attempt.subject.map({ $0 == subject }) ?? true else {
            throw Problem("That is another account. Sign out of the first one before you use it.")
        }
        guard (reply["scope"].string ?? "").split(separator: " ").contains(Substring(Self.scope)) else {
            throw Problem("ChatGPT didn’t allow doomspeed to use your plan.", code: "access_denied")
        }
        let account = Account(
            email: token.claims["email"].string, subject: subject, client: client, identity: identity, access: access,
            refresh: reply["refresh_token"].string, expires: Date(timeIntervalSinceNow: reply["expires_in"].double ?? 3600)
        )
        try save(account)
        return account
    }

    /// A token that is good for the next request. `after` is one that was just refused.
    public func token(after refused: String? = nil) async throws -> String {
        guard let account else { throw Problem("Continue with ChatGPT in Settings first.", status: 401) }
        if account.access != refused, account.expires.timeIntervalSinceNow > 120 { return account.access }
        // The refresh token changes each time and works once, so two requests must never refresh it side by side.
        if let refreshing { return try await refreshing.value.access }
        let task = Task { try await renew(account) }
        refreshing = task
        defer { refreshing = nil }
        return try await task.value.access
    }

    private func renew(_ old: Account) async throws -> Account {
        guard let refresh = old.refresh else { throw Problem("ChatGPT’s sign-in is over. Continue with ChatGPT again.", status: 401) }
        let reply: JSON
        do {
            reply = try await token(["grant_type": "refresh_token", "client_id": old.client, "refresh_token": refresh, "resource": Self.resource])
        } catch let problem as Problem where problem.code == "invalid_grant" {
            throw Problem("ChatGPT’s sign-in is over. Continue with ChatGPT again.", status: 401)
        }
        guard let access = reply["access_token"].string else { throw Problem("ChatGPT’s answer was incomplete.") }
        var new = old
        new.access = access
        new.refresh = reply["refresh_token"].string ?? refresh
        new.identity = reply["id_token"].string ?? old.identity
        new.expires = Date(timeIntervalSinceNow: reply["expires_in"].double ?? 3600)
        // Signed out in the meantime.
        guard account?.client == old.client else { throw CancellationError() }
        try save(new)
        return new
    }

    private func token(_ values: [String: String]) async throws -> JSON {
        var request = URLRequest(url: issuer.appending(path: "api/accounts/oauth/token"), timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = OAuth.form(values)
        let (data, status) = try await http.load(request, from: "ChatGPT")
        let reply = JSON(data: data) ?? JSON(nil)
        guard status == 200 else {
            let code = reply["error"].string ?? reply["error"]["code"].string
            throw Problem(reply["error_description"].string ?? reply["error"]["message"].string ?? "ChatGPT refused the sign-in (error \(status)).", status: status, code: code)
        }
        return reply
    }

    /// Forgets the sign-in here even if ChatGPT can't be told.
    public func signOut() async throws {
        guard let account else { return }
        try save(nil)
        guard let refresh = account.refresh else { return }
        var request = URLRequest(url: issuer.appending(path: "api/accounts/oauth/revoke"), timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = OAuth.form(["token": refresh, "token_type_hint": "refresh_token", "client_id": account.client] as [String: String])
        let (_, status) = try await http.load(request, from: "ChatGPT")
        guard (200..<300).contains(status) else { throw Problem("Signed out on this phone, but ChatGPT didn’t confirm it. You can remove doomspeed in ChatGPT’s settings.") }
    }
}

/// Lets OpenRouter make a key for doomspeed, so that nobody has to copy one: https://openrouter.ai/docs/guides/overview/auth/oauth
public enum OpenRouter {
    public struct Attempt: Sendable {
        public let page: URL
        let verifier, state: String
    }

    public static func begin(callback: URL) -> Attempt {
        let verifier = OAuth.random(), state = OAuth.random()
        var page = URLComponents(string: "https://openrouter.ai/auth")!
        page.percentEncodedQuery = String(decoding: OAuth.form([
            "callback_url": callback.absoluteString, "code_challenge": OAuth.challenge(for: verifier), "code_challenge_method": "S256", "state": state,
        ] as [String: String]), as: UTF8.self)
        return Attempt(page: page.url!, verifier: verifier, state: state)
    }

    /// Returns the key.
    public static func finish(_ attempt: Attempt, with answer: [String: String], service: URL = Provider.openRouter.base) async throws -> String {
        guard answer["state"].map({ $0 == attempt.state }) ?? true, let code = answer["code"] else { throw Problem(answer["error_description"] ?? "OpenRouter didn’t complete the sign-in.") }
        var request = URLRequest(url: service.appending(path: "auth/keys"), timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["code": code, "code_verifier": attempt.verifier, "code_challenge_method": "S256"])
        let (data, status) = try await HTTP().load(request, from: "OpenRouter")
        guard status == 200, let key = JSON(data: data)?["key"].string else { throw Provider.openRouter.problem(status, data) }
        return key
    }
}
