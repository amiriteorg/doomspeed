import AuthenticationServices
import DoomCore
import UIKit

/// Shows a provider's own sign-in page. The app sees neither the page nor what is typed there, only the answer that the
/// provider sends back to the phone.
@MainActor
enum BrowserSignIn {
    private final class Anchor: NSObject, ASWebAuthenticationPresentationContextProviding {
        func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
            let scene = UIApplication.shared.connectedScenes.lazy.compactMap { $0 as? UIWindowScene }.first!
            return scene.keyWindow ?? ASPresentationAnchor(windowScene: scene)
        }
    }

    private static let scheme = "doomspeed"

    /// `begin` turns the address on this phone into the provider's page, and into what to do with the answer.
    static func run<T: Sendable>(path: String, host: String, begin: (URL) async throws -> (page: URL, finish: ([String: String]) async throws -> T)) async throws -> T {
        let loopback = try Loopback(path: path, next: URL(string: "\(scheme)://signed-in")!)
        defer { loopback.stop() }
        var callback = URLComponents(url: try await loopback.start(), resolvingAgainstBaseURL: false)!
        callback.host = host
        let (page, finish) = try await begin(callback.url!)

        let anchor = Anchor()
        let session = ASWebAuthenticationSession(url: page, callback: .customScheme(scheme)) { _, error in
            // The answer came through the loopback before. Without one, the person closed the page.
            if error != nil { loopback.stop() }
        }
        session.presentationContextProvider = anchor
        guard session.start() else { throw Problem("The sign-in page couldn’t be opened.") }
        defer { session.cancel() }
        let answer = try await loopback.answer()
        withExtendedLifetime(anchor) {}
        return try await finish(answer)
    }

    /// A connector's sign-in. Its answer goes to the host, which then sends the browser back here and says how it went.
    static func run(page: URL) async throws -> ConnectorAnswer {
        let (links, next) = AsyncThrowingStream<URL, any Error>.makeStream()
        let anchor = Anchor()
        let session = ASWebAuthenticationSession(url: page, callback: .customScheme(scheme)) { link, error in
            if let link { next.yield(link) }
            // Without a link, the person closed the page.
            next.finish()
        }
        session.presentationContextProvider = anchor
        guard session.start() else { throw Problem("The sign-in page couldn’t be opened.") }
        defer { session.cancel() }
        for try await link in links {
            guard let answer = ConnectorAnswer(link: link) else { break }
            return answer
        }
        withExtendedLifetime(anchor) {}
        throw CancellationError()
    }
}
