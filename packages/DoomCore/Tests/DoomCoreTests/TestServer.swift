import Foundation
import Network
import Synchronization
@testable import DoomCore

/// A small web server that answers as a test tells it to.
final class TestServer: Sendable {
    struct Request: Sendable {
        var method: String, path: String, query: [String: String], headers: [String: String], body: Data
        var json: JSON { JSON(data: body) ?? JSON(nil) }
        var form: [String: String] { TestServer.items(String(decoding: body, as: UTF8.self)) }
    }

    struct Reply: Sendable {
        var status = 200
        var pieces: [Data]
        var pause = Duration.zero
        /// Keeps the connection open after the last piece, like a stream that has nothing to say for now.
        var stays = false

        static func json(_ value: sending Any, status: Int = 200) -> Reply { Reply(status: status, pieces: [try! JSONSerialization.data(withJSONObject: value)]) }
        static func events(_ payloads: [String], pause: Duration = .zero, stays: Bool = false) -> Reply {
            Reply(pieces: payloads.map { Data("data: \($0)\n\n".utf8) }, pause: pause, stays: stays)
        }
    }

    private let listener: NWListener
    private let handler: @Sendable (Request) -> Reply
    private let seen = Mutex<[Request]>([])
    private let closed = Mutex(0)
    let url: URL

    var requests: [Request] { seen.withLock { $0 } }
    /// Connections that the client ended while the server still had something to say.
    var hungUp: Int { closed.withLock { $0 } }

    init(_ handler: @escaping @Sendable (Request) -> Reply) async throws {
        self.handler = handler
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        let connections = AsyncStream<NWConnection>.makeStream()
        listener.newConnectionHandler = { connections.continuation.yield($0) }
        let ready = AsyncStream<UInt16>.makeStream()
        listener.stateUpdateHandler = { if $0 == .ready { ready.continuation.yield(listener.port!.rawValue) } }
        listener.start(queue: .global())
        var port: UInt16 = 0
        for await value in ready.stream { port = value; break }
        url = URL(string: "http://127.0.0.1:\(port)")!
        Task { [weak self] in for await connection in connections.stream { self?.serve(connection) } }
    }

    deinit { listener.cancel() }

    static func items(_ text: String) -> [String: String] {
        Dictionary(text.split(separator: "&").map { pair in
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map { $0.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? "" }
            return (parts[0], parts.count > 1 ? parts[1] : "")
        }) { $1 }
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: .global())
        Task {
            var data = Data()
            while let more = await Self.receive(connection) {
                data += more
                guard let request = Self.parse(data) else { continue }
                seen.withLock { $0.append(request) }
                await send(handler(request), over: connection)
                break
            }
            connection.cancel()
        }
    }

    private static func receive(_ connection: NWConnection) async -> Data? {
        await withCheckedContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, _, _ in continuation.resume(returning: data) }
        }
    }

    private static func parse(_ data: Data) -> Request? {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let lines = String(decoding: data[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let headers = Dictionary(lines.dropFirst().map { line in
            let parts = line.split(separator: ":", maxSplits: 1)
            return (parts[0].lowercased(), parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : "")
        }) { $1 }
        let body = data[end.upperBound...]
        guard body.count >= Int(headers["content-length"] ?? "0") ?? 0 else { return nil }
        let first = lines[0].split(separator: " "), target = first[1].split(separator: "?", maxSplits: 1)
        return Request(method: String(first[0]), path: String(target[0]), query: target.count > 1 ? items(String(target[1])) : [:], headers: headers, body: Data(body))
    }

    private func send(_ reply: Reply, over connection: NWConnection) async {
        func write(_ data: Data) async -> Bool {
            await withCheckedContinuation { continuation in connection.send(content: data, completion: .contentProcessed { continuation.resume(returning: $0 == nil) }) }
        }
        // Without a type, the system holds back the first 512 bytes to guess one. Every real service names it.
        let type = reply.pieces.first?.starts(with: Data("{".utf8)) == true ? "application/json" : "text/event-stream"
        guard await write(Data("HTTP/1.1 \(reply.status) X\r\nContent-Type: \(type)\r\nConnection: close\r\n\r\n".utf8)) else { return }
        for piece in reply.pieces {
            if reply.pause > .zero { try? await Task.sleep(for: reply.pause) }
            // Not `connection.state`: it can still say "preparing" after the request was read.
            guard await write(piece) else { closed.withLock { $0 += 1 }; return }
        }
        if reply.stays {
            _ = await Self.receive(connection)
            closed.withLock { $0 += 1 }
        } else {
            await withCheckedContinuation { continuation in connection.send(content: nil, isComplete: true, completion: .contentProcessed { _ in continuation.resume() }) }
        }
    }
}

/// Waits for something that happens elsewhere.
func eventually(_ what: String, within limit: Duration = .seconds(10), _ condition: @Sendable () async -> Bool) async throws {
    let end = ContinuousClock.now + limit
    while !(await condition()) {
        guard .now < end else { throw Problem("never happened: \(what)") }
        try await Task.sleep(for: .milliseconds(5))
    }
}

/// A value that a test and a server both use.
final class Shared<Value: Sendable>: Sendable {
    private let value: Mutex<Value>
    init(_ value: Value) { self.value = Mutex(value) }
    func withLock<T: Sendable>(_ body: (inout Value) throws -> T) rethrows -> T { try value.withLock { try body(&$0) } }
}
