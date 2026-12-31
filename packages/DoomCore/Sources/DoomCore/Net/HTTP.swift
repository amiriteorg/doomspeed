import Foundation
import Synchronization

/// Splits server-sent events into their payloads, wherever the network cuts them.
struct EventStreamParser {
    private var buffer = Data()

    /// The payloads that are complete now.
    mutating func append(_ data: Data) -> [Data] {
        buffer.append(data)
        var start = buffer.startIndex, payloads: [Data] = []
        defer { buffer = Data(buffer[start...]) }
        while let newline = buffer[start...].firstIndex(of: 0x0A) {
            var line = buffer[start..<newline]
            start = buffer.index(after: newline)
            if line.last == 0x0D { line = line.dropLast() }
            // Every service here sends each payload on one line. Comments and names are skipped.
            guard line.starts(with: Self.prefix) else { continue }
            line = line.dropFirst(Self.prefix.count)
            if line.first == 0x20 { line = line.dropFirst() }
            if !line.isEmpty { payloads.append(Data(line)) }
        }
        return payloads
    }

    private static let prefix = Data("data:".utf8)
}

/// Requests whose answer is used while it arrives.
///
/// `URLSession.bytes` hands over single bytes. This hands over each piece as it comes from the network. Connections are
/// kept, so the next request to the same server doesn't have to wait for a handshake.
public final class HTTP: NSObject, URLSessionDataDelegate, Sendable {
    private enum Part: Sendable { case response(Int), data(Data) }

    private let parts = Mutex<[Int: AsyncThrowingStream<Part, any Error>.Continuation]>([:])
    private let sessions = Mutex<URLSession?>(nil)

    private var session: URLSession {
        sessions.withLock { session in
            if let session { return session }
            // Nothing that is said here is cached on the phone, and no cookies are kept.
            let configuration = URLSessionConfiguration.ephemeral
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            configuration.httpCookieStorage = nil
            configuration.timeoutIntervalForResource = 6 * 3600
            let made = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
            session = made
            return made
        }
    }

    public func close() { sessions.withLock { $0?.invalidateAndCancel(); $0 = nil } }

    /// Starts a request and hands over its parts in order. The request ends with the loop over them.
    private func parts(of request: URLRequest, from server: String, _ take: (Part) throws -> Void) async throws {
        let task = session.dataTask(with: request)
        let (stream, continuation) = AsyncThrowingStream<Part, any Error>.makeStream()
        parts.withLock { $0[task.taskIdentifier] = continuation }
        defer {
            _ = parts.withLock { $0.removeValue(forKey: task.taskIdentifier) }
            task.cancel()
        }
        try await withTaskCancellationHandler {
            task.resume()
            do {
                for try await part in stream { try take(part) }
            } catch let error as URLError {
                if error.code == .cancelled { throw CancellationError() }
                throw Self.explain(error, server)
            }
        } onCancel: {
            task.cancel()
        }
        try Task.checkCancellation()
    }

    /// The whole answer, whatever its status.
    func load(_ request: URLRequest, from server: String) async throws -> (Data, Int) {
        var status = 0, answer = Data()
        try await parts(of: request, from: server) { part in
            switch part {
            case .response(let code): status = code
            case .data(let data): answer.append(data)
            }
        }
        return (answer, status)
    }

    /// Hands over the payloads of each piece that arrives. Throws if the status isn't 200, with what the server said.
    func stream(_ request: URLRequest, from server: String, refused: (Int, Data) -> Problem, onPayloads: ([Data]) throws -> Void) async throws {
        var parser = EventStreamParser(), status = 0, refusal = Data()
        try await parts(of: request, from: server) { part in
            switch part {
            case .response(let code): status = code
            case .data(let data) where status == 200:
                let payloads = parser.append(data)
                if !payloads.isEmpty { try onPayloads(payloads) }
            case .data(let data): if refusal.count < 100_000 { refusal.append(data) }
            }
        }
        if status != 200 { throw refused(status, refusal) }
    }

    static func explain(_ error: URLError, _ server: String) -> any Error {
        switch error.code {
        case .cancelled: CancellationError()
        case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff: Problem("This phone is offline.", code: "offline")
        case .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed: Problem("\(server) can’t be reached.", code: "unreachable")
        case .networkConnectionLost, .timedOut: Problem("The connection to \(server) was lost.", code: "lost")
        case .appTransportSecurityRequiresSecureConnection: Problem("The address has to start with https, unless it is on this network.", code: "insecure")
        default: Problem(error.localizedDescription, code: "network")
        }
    }

    // MARK: URLSessionDataDelegate

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        _ = parts.withLock { $0[dataTask.taskIdentifier] }?.yield(.response((response as? HTTPURLResponse)?.statusCode ?? 0))
        completionHandler(.allow)
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        _ = parts.withLock { $0[dataTask.taskIdentifier] }?.yield(.data(data))
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        parts.withLock { $0[task.taskIdentifier] }?.finish(throwing: error)
    }

    /// Keys and prompts go to the server they were meant for and nowhere else.
    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
