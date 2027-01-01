import Foundation
import Network
import QuartzCore
import Synchronization

/// A model on this phone that answers at a fixed pace.
nonisolated final class FakeModel: Sendable {
    static let port: UInt16 = 8123
    let sent = Mutex<[(bytes: Int, at: Double)]>([])
    private let queue = DispatchQueue(label: "fake", qos: .userInitiated)
    private let listener: NWListener
    private let now = Mutex<(text: String, piece: Int, pause: Double)>(("", 1, 1))
    private var piece: Int { now.withLock { $0.piece } }
    private var pause: Double { now.withLock { $0.pause } }

    func set(_ text: String, _ piece: Int, _ pause: Double) {
        now.withLock { $0 = (text, piece, pause) }
        sent.withLock { $0 = [] }
    }

    init() throws {
        let parameters = NWParameters.tcp
        (parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)?.noDelay = true
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: Self.port)!)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] in self?.serve($0) }
        listener.start(queue: queue)
    }

    private func serve(_ line: NWConnection) { line.start(queue: queue); read(line, Data()) }

    private func read(_ line: NWConnection, _ old: Data) {
        line.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isOver, error in
            guard let self, let data, error == nil else { return }
            let all = old + data
            guard let end = all.range(of: Data("\r\n\r\n".utf8)) else { return self.read(line, all) }
            let head = String(decoding: all[..<end.lowerBound], as: UTF8.self)
            let length = head.split(separator: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }.flatMap { Int($0.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) } ?? 0
            guard all.count - end.upperBound >= length else { return self.read(line, all) }
            if head.contains("/models") {
                let body = #"{"data":[{"id":"speed-1"}]}"#
                line.send(content: Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)".utf8), completion: .contentProcessed { _ in self.read(line, Data()) })
            } else {
                line.send(content: Data("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n".utf8), completion: .contentProcessed { _ in })
                self.stream(line, Array(self.now.withLock { $0.text }), 0, 0)
            }
        }
    }

    private func chunk(_ object: [String: Any]) -> Data {
        let json = try! JSONSerialization.data(withJSONObject: object)
        let body = Data("data: ".utf8) + json + Data("\n\n".utf8)
        return Data("\(String(body.count, radix: 16))\r\n".utf8) + body + Data("\r\n".utf8)
    }

    private func stream(_ line: NWConnection, _ text: [Character], _ start: Int, _ bytes: Int) {
        if start >= text.count {
            let done = Data("data: [DONE]\n\n".utf8)
            line.send(content: chunk(["choices": [["index": 0, "delta": [:], "finish_reason": "stop"]]]) + Data("\(String(done.count, radix: 16))\r\n".utf8) + done + Data("\r\n0\r\n\r\n".utf8), completion: .contentProcessed { _ in self.read(line, Data()) })
            return
        }
        let end = min(start + piece, text.count), some = String(text[start..<end]), all = bytes + some.utf8.count
        sent.withLock { $0.append((all, CACurrentMediaTime())) }
        line.send(content: chunk(["choices": [["index": 0, "delta": ["content": some]]]]), completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else { return }
            self.queue.asyncAfter(deadline: .now() + self.pause) { self.stream(line, text, end, all) }
        })
    }
}
