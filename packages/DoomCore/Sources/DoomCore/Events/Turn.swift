import Foundation

/// One prompt and everything that came back. A value, so the same events always make the same turn.
public struct Turn: Sendable, Equatable, Codable, Identifiable {
    public enum Status: Sendable, Equatable, Codable {
        /// Written on this phone. Nobody else has it yet.
        case sending
        /// The host has it, the agent doesn't yet.
        case queued
        case running
        case finished
        case stopped
        case failed(String)
        /// The connection or the app went away before the end was seen, and nobody can say what the end was.
        case unknown

        public var isOver: Bool {
            switch self {
            case .sending, .queued, .running: false
            case .finished, .stopped, .failed, .unknown: true
            }
        }
    }

    public enum Part: Sendable, Equatable {
        case text(MarkdownStream)
        case thought(String)
        case tool(ToolCall)
        case notice(String)
        /// What the person allowed, rejected or chose.
        /// `role` is nil if the choice isn't known to this app.
        case decision(title: String, subject: String, choice: String, role: Approval.Option.Role?)
    }

    /// The id of the run. It is made on the phone, so that sending twice can't start two runs.
    public let id: String
    public let prompt: String
    /// The answer that was worked out on the phone, if that was enough.
    public var instant: Instant?
    /// Who answered: the model or agent, and where it ran.
    public var source: String
    public var parts: [Part] = []
    public var plan: [PlanStep] = []
    public var approvals: [Approval] = []
    public var usage: Usage?
    public var status: Status
    public var sent: Date
    /// Seconds from the prompt to the first sign of an answer, and to the end.
    public var first: Double?
    public var duration: Double?

    private var startsPassage = false

    public init(id: String, prompt: String, instant: Instant? = nil, source: String, status: Status = .sending, sent: Date) {
        (self.id, self.prompt, self.instant, self.source, self.sent) = (id, prompt, instant, source, sent)
        self.status = instant == nil ? status : .finished
    }

    public var answer: String {
        parts.compactMap { if case .text(let text) = $0 { text.source } else { nil } }.joined(separator: "\n\n")
    }

    /// The call the agent is waiting for, if it is the last thing it did.
    public var openTool: ToolCall? {
        guard case .tool(let call) = parts.last, call.status == .running else { return nil }
        return call
    }

    public mutating func apply(_ event: Event, at now: Date) {
        guard !status.isOver else { return }
        switch event {
        case .running: status = .running
        case .text(let text): append(text)
        case .textBreak: startsPassage = true
        case .thought(let text): think(text)
        case .tool(let update): apply(update)
        case .plan(let steps): plan = steps
        case .usage(let new): usage = (usage ?? Usage()).updated(by: new)
        case .notice(let text): if parts.last != .notice(text) { parts.append(.notice(text)) }
        case .request(let request):
            approvals.removeAll { $0.id == request.id }
            approvals.append(request)
        case .answered(let id, let option):
            if let request = approvals.first(where: { $0.id == id }) {
                let chosen = request.options.first { $0.id == option }
                // What was allowed from now on can be more than what was asked about, so the thread keeps saying what it was.
                let covers = chosen?.role == .allowAlways ? chosen?.detail ?? "" : ""
                let choice = [chosen?.label ?? option, covers].filter { !$0.isEmpty }.joined(separator: ": ")
                let files = request.changes.map(\.path).filter { !request.subject.contains($0) }
                let subject = (files + [request.subject]).filter { !$0.isEmpty }.joined(separator: "\n")
                parts.append(.decision(title: request.title, subject: subject, choice: choice, role: chosen?.role))
            }
            approvals.removeAll { $0.id == id }
        case .requestClosed(let id): approvals.removeAll { $0.id == id }
        case .finished: end(.finished, at: now)
        case .stopped: end(.stopped, at: now)
        case .failed(let reason): end(.failed(reason), at: now)
        case .starting, .ready, .unavailable, .info, .title, .prompt: return
        }
        switch event {
        case .text, .thought, .tool, .plan, .request:
            if status != .running { status = .running }
            if first == nil { first = max(0, now.timeIntervalSince(sent)) }
        default: break
        }
    }

    public mutating func end(_ end: Status, at now: Date) {
        guard !status.isOver, end.isOver else { return }
        status = end
        duration = max(0, now.timeIntervalSince(sent))
        approvals = []
        // A call that nobody reported the end of didn't necessarily succeed.
        for index in parts.indices {
            if case .tool(var call) = parts[index], call.status == .running {
                call.status = end == .finished ? .done : .failed
                parts[index] = .tool(call)
            }
        }
    }

    private mutating func append(_ text: String) {
        if !startsPassage, let last = parts.indices.last, case .text(var stream) = parts[last] {
            // Taken out while it changes, so that the text isn't copied each time.
            parts[last] = .notice("")
            stream.append(text)
            parts[last] = .text(stream)
            return
        }
        // Agents often open a passage with blank lines, which would leave a gap.
        let trimmed = text.drop { $0.isWhitespace }
        guard !trimmed.isEmpty else { return }
        startsPassage = false
        parts.append(.text(MarkdownStream(String(trimmed))))
    }

    private mutating func think(_ text: String) {
        if !startsPassage, let last = parts.indices.last, case .thought(var thought) = parts[last] {
            parts[last] = .notice("")
            thought += text
            parts[last] = .thought(thought)
            return
        }
        let trimmed = text.drop { $0.isWhitespace }
        guard !trimmed.isEmpty else { return }
        startsPassage = false
        parts.append(.thought(String(trimmed)))
    }

    private mutating func apply(_ update: ToolUpdate) {
        // The call is nearly always one of the last things.
        for index in parts.indices.reversed() {
            if case .tool(var call) = parts[index], call.id == update.id {
                parts[index] = .notice("")
                call.apply(update)
                parts[index] = .tool(call)
                return
            }
        }
        var call = ToolCall(id: update.id)
        call.apply(update)
        parts.append(.tool(call))
    }
}

extension Turn.Part: Codable {
    private enum Keys: CodingKey { case text, thought, tool, notice, decision, subject, choice, role }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: Keys.self)
        if let text = try values.decodeIfPresent(String.self, forKey: .text) { self = .text(MarkdownStream(text)) }
        else if let thought = try values.decodeIfPresent(String.self, forKey: .thought) { self = .thought(thought) }
        else if let call = try values.decodeIfPresent(ToolCall.self, forKey: .tool) { self = .tool(call) }
        else if let title = try values.decodeIfPresent(String.self, forKey: .decision) {
            self = try .decision(title: title, subject: values.decode(String.self, forKey: .subject), choice: values.decode(String.self, forKey: .choice), role: values.decodeIfPresent(Approval.Option.Role.self, forKey: .role))
        } else { self = try .notice(values.decode(String.self, forKey: .notice)) }
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: Keys.self)
        switch self {
        case .text(let text): try values.encode(text.source, forKey: .text)
        case .thought(let text): try values.encode(text, forKey: .thought)
        case .tool(let call): try values.encode(call, forKey: .tool)
        case .notice(let text): try values.encode(text, forKey: .notice)
        case .decision(let title, let subject, let choice, let role):
            try values.encode(title, forKey: .decision)
            try values.encode(subject, forKey: .subject)
            try values.encode(choice, forKey: .choice)
            try values.encodeIfPresent(role, forKey: .role)
        }
    }
}
