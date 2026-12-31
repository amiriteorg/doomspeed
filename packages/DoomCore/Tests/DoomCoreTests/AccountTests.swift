import Foundation
import Security
import Synchronization
import Testing
@testable import DoomCore

/// Plays the provider: registers, signs, refreshes and revokes, as OpenAI's documentation says.
private final class FakeChatGPT: Sendable {
    struct State {
        var nonce = "", challenge = ""
        var refresh = "refresh-0", count = 0
        var subject = "user-1", scope = "openid email chatgpt.tokens.use.direct", issued = "oaiapp_1"
        var signsWithAnotherKey = false
        var revoked: [String] = []
    }

    let state = Shared(State())
    let server: TestServer

    init() async throws {
        let key = try Self.newKey(), other = try Self.newKey()
        let published = Self.published(key.value), address = Shared("")
        server = try await TestServer { [state] request in
            state.withLock { state in
                switch request.path {
                case "/.well-known/jwks.json": return .init(pieces: [published])
                case "/api/accounts/oauth/revoke":
                    state.revoked.append(request.form["token"] ?? "")
                    return .json([:] as [String: String])
                case "/api/accounts/oauth/token":
                    let form = request.form
                    if form["grant_type"] == "refresh_token" {
                        // Each one works once.
                        guard form["refresh_token"] == state.refresh else { return .json(["error": "invalid_grant"], status: 400) }
                    } else {
                        guard form["code"] == "code-1", form["client_id"] == state.issued, form["resource"] == "https://api.openai.com/v1",
                              OAuth.challenge(for: form["code_verifier"] ?? "") == state.challenge else { return .json(["error": "invalid_grant"], status: 400) }
                    }
                    state.count += 1
                    state.refresh = "refresh-\(state.count)"
                    let claims: [String: Any] = [
                        "iss": address.withLock { $0 }, "aud": state.issued, "sub": state.subject, "email": "a@example.com", "nonce": state.nonce,
                        "exp": Date().timeIntervalSince1970 + 600,
                    ]
                    return .json([
                        "access_token": "access-\(state.count)", "refresh_token": state.refresh, "expires_in": 3600, "scope": state.scope,
                        "id_token": Self.sign(claims, with: state.signsWithAnotherKey ? other.value : key.value),
                    ] as [String: Any])
                default: return .init(status: 404, pieces: [])
                }
            }
        }
        address.withLock { $0 = server.url.absoluteString }
    }

    private struct Key: @unchecked Sendable { let value: SecKey }

    private static func newKey() throws -> Key {
        let key = SecKeyCreateRandomKey([kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048] as CFDictionary, nil)
        return try Key(value: #require(key))
    }

    /// The public key as providers publish it.
    private static func published(_ key: SecKey) -> Data {
        let der = [UInt8](SecKeyCopyExternalRepresentation(SecKeyCopyPublicKey(key)!, nil)! as Data)
        // SEQUENCE { INTEGER modulus, INTEGER exponent }, with lengths of two bytes and one.
        let modulus = Data(der[8..<(8 + Int(der[6]) << 8 + Int(der[7]))]).drop { $0 == 0 }, exponent = Data(der.suffix(3))
        return try! JSONSerialization.data(withJSONObject: ["keys": [["kid": "k1", "kty": "RSA", "alg": "RS256", "n": Data(modulus).base64URL, "e": exponent.base64URL]]])
    }

    private static func sign(_ claims: [String: Any], with key: SecKey) -> String {
        let text = [["alg": "RS256", "kid": "k1"], claims].map { try! JSONSerialization.data(withJSONObject: $0).base64URL }.joined(separator: ".")
        return text + "." + (SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256, Data(text.utf8) as CFData, nil)! as Data).base64URL
    }

    /// The person agrees on the provider's page, and the browser goes back to the app.
    func agree(_ attempt: ChatGPT.Attempt, adding: [String: String] = [:]) -> [String: String] {
        let page = TestServer.items(attempt.page.query(percentEncoded: true)!)
        return state.withLock { state in
            state.nonce = page["nonce"]!
            state.challenge = page["code_challenge"]!
            return ["code": "code-1", "state": page["state"]!, "client_id": state.issued].merging(adding) { $1 }
        }
    }
}

@Suite struct Accounts {
    private let callback = URL(string: "http://127.0.0.1:5000/auth/callback")!

    @Test func continueWithChatGPT() async throws {
        let provider = try await FakeChatGPT(), secrets = SecretsInMemory()
        let app = ChatGPT(secrets: secrets, issuer: provider.server.url)
        let first = try await app.begin(callback: callback), page = TestServer.items(first.page.query(percentEncoded: true)!)
        #expect(first.page.path() == "/api/accounts/authorize")
        #expect(page["client_id"] == "dynamic_agent_client" && page["agent_name_hint"] == "doomspeed" && page["redirect_uri"] == "http://127.0.0.1:5000/auth/callback")
        #expect(page["scope"] == "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct" && page["code_challenge_method"] == "S256")
        #expect(page["ext_agent_host_id"]?.hasPrefix("urn:uuid:") == true && page["resource"] == "https://api.openai.com/v1")

        #expect(try await app.finish(first, with: provider.agree(first)).email == "a@example.com")
        #expect(try await app.token() == "access-1")

        // Signing in again uses the same registration.
        let second = try await app.begin(callback: callback), again = TestServer.items(second.page.query(percentEncoded: true)!)
        #expect(again["client_id"] == "oaiapp_1" && again["agent_name_hint"] == nil && again["login_hint"] == "a@example.com" && again["id_token_hint"] != nil)
        #expect(again["ext_agent_host_id"] == page["ext_agent_host_id"])

        try await app.signOut()
        #expect(app.account == nil && provider.state.withLock { $0.revoked } == ["refresh-1"])
        await #expect(throws: Problem.self) { try await app.token() }
    }

    /// A refresh token works once. Two requests at the same time must not both use it.
    @Test func tokensAreRefreshedOnce() async throws {
        let provider = try await FakeChatGPT(), app = ChatGPT(secrets: SecretsInMemory(), issuer: provider.server.url)
        let attempt = try await app.begin(callback: callback)
        try await app.finish(attempt, with: provider.agree(attempt))
        let tokens = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<8 { group.addTask { try await app.token(after: "access-1") } }
            return try await group.reduce(into: Set<String>()) { $0.insert($1) }
        }
        #expect(tokens == ["access-2"] && app.account?.refresh == "refresh-2")
        provider.state.withLock { $0.refresh = "revoked elsewhere" }
        await #expect(throws: Problem("ChatGPT’s sign-in is over. Continue with ChatGPT again.", status: 401)) { try await app.token(after: "access-2") }
    }

    @Test func forgedAnswersAreRefused() async throws {
        let provider = try await FakeChatGPT(), app = ChatGPT(secrets: SecretsInMemory(), issuer: provider.server.url)
        func isRefused(_ what: String, adding: [String: String] = [:], _ change: (inout FakeChatGPT.State) -> Void = { _ in }) async throws {
            let attempt = try await app.begin(callback: callback), answer = provider.agree(attempt, adding: adding)
            provider.state.withLock { change(&$0) }
            await #expect(throws: Problem.self, "\(what)") { try await app.finish(attempt, with: answer) }
            #expect(app.account == nil, "\(what)")
        }
        try await isRefused("another attempt's state", adding: ["state": "x"])
        try await isRefused("no registration", adding: ["client_id": "dynamic_agent_client"])
        try await isRefused("the person said no", adding: ["error": "access_denied"])
        try await isRefused("another sign-in's nonce") { $0.nonce = "x" }
        try await isRefused("signed by someone else") { $0.signsWithAnotherKey = true }
        provider.state.withLock { $0.signsWithAnotherKey = false }
        try await isRefused("no permission to use the plan") { $0.scope = "openid" }
        provider.state.withLock { $0.scope = "chatgpt.tokens.use.direct" }

        // Another person's account must not take the place of this one without a sign-out.
        let mine = try await app.begin(callback: callback)
        try await app.finish(mine, with: provider.agree(mine))
        let theirs = try await app.begin(callback: callback), answer = provider.agree(theirs)
        provider.state.withLock { $0.subject = "user-2" }
        await #expect(throws: Problem.self) { try await app.finish(theirs, with: answer) }
        #expect(app.account?.access == "access-\(provider.state.withLock { $0.count } - 1)")
    }

    @Test func theBrowserComesBackToTheApp() async throws {
        let loopback = try Loopback(path: "/auth/callback", next: URL(string: "doomspeed://signed-in")!)
        let url = try await loopback.start()
        defer { loopback.stop() }
        #expect(url.host() == "127.0.0.1" && url.path() == "/auth/callback")
        let stray = try await HTTP().load(URLRequest(url: url.deletingLastPathComponent().appending(path: "favicon.ico")), from: "x")
        #expect(stray.1 == 404)
        async let answer = loopback.answer()
        let back = try await HTTP().load(URLRequest(url: URL(string: "\(url)?code=a%2Bb&scope=x+y&state=s")!), from: "x")
        #expect(back.1 == 302)
        #expect(try await answer == ["code": "a+b", "scope": "x y", "state": "s"])
    }

    @Test func givingUpEndsTheWait() async throws {
        let loopback = try Loopback(path: "/callback", next: URL(string: "doomspeed://signed-in")!)
        _ = try await loopback.start()
        let task = Task { try await loopback.answer() }
        try await Task.sleep(for: .milliseconds(20))
        loopback.stop()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func openRouterMakesAKey() async throws {
        let attempt = OpenRouter.begin(callback: URL(string: "http://localhost:5000/callback")!), page = TestServer.items(attempt.page.query(percentEncoded: true)!)
        let server = try await TestServer { request in
            OAuth.challenge(for: request.json["code_verifier"].string ?? "") == page["code_challenge"] && request.path == "/auth/keys" ? .json(["key": "made"]) : .json(["error": ["message": "no"]], status: 400)
        }
        #expect(try await OpenRouter.finish(attempt, with: ["code": "c", "state": page["state"]!], service: server.url) == "made")
        await #expect(throws: Problem.self) { try await OpenRouter.finish(attempt, with: ["code": "c", "state": "x"], service: server.url) }
    }
}
