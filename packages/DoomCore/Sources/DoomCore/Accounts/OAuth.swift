import CryptoKit
import Foundation
import Network
import Security
import Synchronization

enum OAuth {
    static func random() -> String { Data((0..<32).map { _ in UInt8.random(in: .min ... .max) }).base64URL }
    static func challenge(for verifier: String) -> String { Data(SHA256.hash(data: Data(verifier.utf8))).base64URL }

    static func form(_ values: some Sequence<(key: String, value: String)>) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        func escaped(_ text: String) -> String { text.addingPercentEncoding(withAllowedCharacters: allowed) ?? "" }
        return Data(values.map { "\(escaped($0.key))=\(escaped($0.value))" }.joined(separator: "&").utf8)
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    init?(base64URL text: String) {
        let plain = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        self.init(base64Encoded: plain + String(repeating: "=", count: (4 - plain.count % 4) % 4))
    }
}

/// Where the browser returns to after a sign-in: a port on the phone itself, open only while someone signs in.
///
/// Providers accept this from apps without a server of their own. Only programs on this phone can reach it, and what
/// they send is worth nothing without the state and the verifier, which never leave the app.
public final class Loopback: Sendable {
    private let listener: NWListener
    private let path: String
    /// Opened when the browser is done, which closes it.
    private let next: URL
    private let result: Mutex<(waiting: CheckedContinuation<[String: String], any Error>?, done: Result<[String: String], any Error>?)> = Mutex((nil, nil))

    public init(path: String, next: URL) throws {
        self.path = path
        self.next = next
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    /// Starts to listen and returns the address for the provider.
    public func start() async throws -> URL {
        listener.newConnectionHandler = { [weak self] in self?.take($0) }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            let once = Mutex<CheckedContinuation<Void, any Error>?>(continuation)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: once.withLock { $0?.resume(); $0 = nil }
                case .failed(let error), .waiting(let error): once.withLock { $0?.resume(throwing: error); $0 = nil }
                case .cancelled: once.withLock { $0?.resume(throwing: CancellationError()); $0 = nil }
                default: break
                }
            }
            listener.start(queue: .global(qos: .userInitiated))
        }
        guard let port = listener.port, let url = URL(string: "http://127.0.0.1:\(port.rawValue)\(path)") else { throw Problem("The phone couldn’t get ready for the sign-in.") }
        return url
    }

    /// What the provider sent back.
    public func answer() async throws -> [String: String] {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let done = result.withLock { result in
                    if result.done == nil { result.waiting = continuation }
                    return result.done
                }
                if let done { continuation.resume(with: done) }
            }
        } onCancel: { finish(.failure(CancellationError())) }
    }

    public func stop() {
        listener.cancel()
        finish(.failure(CancellationError()))
    }

    private func finish(_ new: Result<[String: String], any Error>) {
        let waiting = result.withLock { result in
            if result.done == nil { result.done = new }
            defer { result.waiting = nil }
            return result.waiting
        }
        waiting?.resume(with: new)
    }

    private func take(_ connection: NWConnection) {
        connection.start(queue: .global(qos: .userInitiated))
        read(connection, Data())
    }

    private func read(_ connection: NWConnection, _ start: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isOver, error in
            guard let self else { return connection.cancel() }
            let request = start + (data ?? Data())
            guard request.contains(Data("\r\n".utf8)) else {
                if isOver || error != nil || request.count > 16_384 { connection.cancel() } else { read(connection, request) }
                return
            }
            let line = String(decoding: request.prefix { $0 != 0x0D }, as: UTF8.self).split(separator: " ")
            guard line.count == 3, line[0] == "GET", let parts = URLComponents(string: String(line[1])), parts.path == path else {
                return reply(connection, "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n") {}
            }
            // Forms write a space as "+".
            let items = (parts.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%20")
            var query = URLComponents()
            query.percentEncodedQuery = items
            let values = Dictionary((query.queryItems ?? []).map { ($0.name, $0.value ?? "") }) { first, _ in first }
            reply(connection, "HTTP/1.1 302 Found\r\nLocation: \(next.absoluteString)\r\nContent-Length: 0\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n") { self.finish(.success(values)) }
        }
    }

    private func reply(_ connection: NWConnection, _ text: String, then: @escaping @Sendable () -> Void) {
        connection.send(content: Data(text.utf8), isComplete: true, completion: .contentProcessed { _ in
            then()
            connection.cancel()
        })
    }
}

/// A signed statement of who somebody is.
struct IdentityToken {
    let claims: JSON

    /// Checks the signature, who issued it, for whom, and that it belongs to this sign-in.
    init(_ token: String, keys: JSON, issuer: String, audience: String, nonce: String?, now: Date = Date()) throws {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, let header = Data(base64URL: parts[0]).flatMap(JSON.init(data:)), let claims = Data(base64URL: parts[1]).flatMap(JSON.init(data:)),
              let signature = Data(base64URL: parts[2]) else { throw Self.refusal("isn’t readable") }
        guard header["alg"].string == "RS256", let id = header["kid"].string,
              let key = keys["keys"].array.first(where: { $0["kid"].string == id && $0["kty"].string == "RSA" }).flatMap(Self.key),
              SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256, Data("\(parts[0]).\(parts[1])".utf8) as CFData, signature as CFData, nil)
        else { throw Self.refusal("isn’t signed by the provider") }
        let audiences = claims["aud"].string.map { [$0] } ?? claims["aud"].array.compactMap(\.string)
        guard claims["iss"].string == issuer, audiences.contains(audience) else { throw Self.refusal("is meant for something else") }
        // A phone's clock may be off by a little.
        guard let expires = claims["exp"].double, now.timeIntervalSince1970 < expires + 300 else { throw Self.refusal("is too old") }
        if let nonce, claims["nonce"].string != nonce { throw Self.refusal("belongs to another sign-in") }
        guard claims["sub"].string?.isEmpty == false else { throw Self.refusal("doesn’t say who signed in") }
        self.claims = claims
    }

    private static func refusal(_ reason: String) -> Problem { Problem("The sign-in was refused: the provider’s confirmation \(reason).") }

    private static func key(_ key: JSON) -> SecKey? {
        guard let modulus = key["n"].string.flatMap(Data.init(base64URL:)), let exponent = key["e"].string.flatMap(Data.init(base64URL:)) else { return nil }
        // Two integers in a sequence, as PKCS #1 wants them.
        func field(_ tag: UInt8, _ content: Data) -> Data {
            let count = content.count
            let length = count < 0x80 ? Data([UInt8(count)]) : count < 0x100 ? Data([0x81, UInt8(count)]) : Data([0x82, UInt8(count >> 8), UInt8(count & 0xFF)])
            return Data([tag]) + length + content
        }
        func integer(_ value: Data) -> Data { field(0x02, (value.first ?? 0) >= 0x80 ? Data([0]) + value : value) }
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic]
        return SecKeyCreateWithData(field(0x30, integer(modulus) + integer(exponent)) as CFData, attributes as CFDictionary, nil)
    }
}
