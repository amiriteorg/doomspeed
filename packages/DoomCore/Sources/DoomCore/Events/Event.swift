import Foundation

// What a model or an agent can tell the app. protocol/events.json has an example of every event, and the coordinator's
// tests read the same file. `EventTests` fails when the two sides no longer mean the same.

/// How much an agent may do before it has to ask.
public enum Access: String, Sendable, Codable, CaseIterable { case ask, edits, full }

public struct Model: Sendable, Hashable, Codable, Identifiable {
    public var id: String
    public var name: String
    public var detail: String
    /// The longest answer it can give, in tokens, where a request has to say so.
    public var limit: Int?
    /// Whether it can be asked to show its reasoning.
    public var reasons: Bool?

    public init(id: String, name: String, detail: String = "", limit: Int? = nil, reasons: Bool? = nil) {
        (self.id, self.name, self.detail, self.limit, self.reasons) = (id, name, detail, limit, reasons)
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        name = try values.decodeIfPresent(String.self, forKey: .name) ?? id
        detail = try values.decodeIfPresent(String.self, forKey: .detail) ?? ""
        limit = try values.decodeIfPresent(Int.self, forKey: .limit)
        reasons = try values.decodeIfPresent(Bool.self, forKey: .reasons)
    }
}

/// What a session says about itself once it is ready.
public struct SessionInfo: Sendable, Equatable, Decodable {
    public var id: String?
    public var models: [Model]
    public var current: String?

    public init(id: String? = nil, models: [Model] = [], current: String? = nil) {
        (self.id, self.models, self.current) = (id, models, current)
    }

    private enum Keys: CodingKey { case id, models, current }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: Keys.self)
        id = try values.decodeIfPresent(String.self, forKey: .id)
        models = try values.decodeIfPresent([Model].self, forKey: .models) ?? []
        current = try values.decodeIfPresent(String.self, forKey: .current)
    }
}

public struct ToolCall: Sendable, Hashable, Codable, Identifiable {
    public enum Kind: String, Sendable, Codable {
        case run, read, edit, search, web, agent, other
        /// A newer host may know more kinds than this app.
        public init(from decoder: any Decoder) throws { self = try Kind(rawValue: decoder.singleValueContainer().decode(String.self)) ?? .other }
    }
    public enum Status: String, Sendable, Codable { case running, done, failed }

    public var id: String
    public var kind = Kind.other
    /// The command, path or query. Never a sentence.
    public var title = ""
    public var status = Status.running
    public var output = ""
    public var changes: [FileChange] = []

    public init(id: String, kind: Kind = .other, title: String = "", status: Status = .running, output: String = "", changes: [FileChange] = []) {
        (self.id, self.kind, self.title, self.status, self.output, self.changes) = (id, kind, title, status, output, changes)
    }

    /// Applies what a later report about the same call adds.
    public mutating func apply(_ update: ToolUpdate) {
        if let kind = update.kind { self.kind = kind }
        if let title = update.title, !title.isEmpty { self.title = title }
        if let status = update.status { self.status = status }
        if let output = update.output { self.output = output }
        if let more = update.more { output += more }
        if let changes = update.changes { self.changes = changes }
        // A runaway command shouldn't be able to fill the phone.
        if output.utf8.count > Self.outputLimit { output = "…" + output.suffix(Self.outputLimit / 2) }
    }

    static let outputLimit = 200_000
}

public struct ToolUpdate: Sendable, Equatable, Decodable {
    public var id: String
    public var kind: ToolCall.Kind?
    public var title: String?
    public var status: ToolCall.Status?
    /// Replaces the output.
    public var output: String?
    /// Is added to the output.
    public var more: String?
    public var changes: [FileChange]?

    public init(
        id: String, kind: ToolCall.Kind? = nil, title: String? = nil, status: ToolCall.Status? = nil,
        output: String? = nil, more: String? = nil, changes: [FileChange]? = nil
    ) {
        (self.id, self.kind, self.title, self.status, self.output, self.more, self.changes) = (id, kind, title, status, output, more, changes)
    }
}

public struct FileChange: Sendable, Hashable, Codable {
    public struct Line: Sendable, Hashable, Codable {
        public enum Kind: String, Sendable, Codable { case same, added, removed }
        public var kind: Kind
        public var text: String

        public init(_ kind: Kind, _ text: String) { (self.kind, self.text) = (kind, text) }
    }

    public var path: String
    public var lines: [Line]

    public init(path: String, lines: [Line]) { (self.path, self.lines) = (path, lines) }

    public var added: Int { lines.count { $0.kind == .added } }
    public var removed: Int { lines.count { $0.kind == .removed } }
}

public struct PlanStep: Sendable, Hashable, Codable {
    public enum Status: String, Sendable, Codable { case pending, active, done }
    public var text: String
    public var status: Status

    public init(_ text: String, _ status: Status) { (self.text, self.status) = (text, status) }
}

/// A question that the agent waits for.
public struct Approval: Sendable, Hashable, Codable, Identifiable {
    public struct Option: Sendable, Hashable, Codable, Identifiable {
        public enum Role: String, Sendable, Codable {
            case allow, allowAlways, deny, choice
            /// Something this app doesn't know is never shown as a plain yes or no.
            public init(from decoder: any Decoder) throws { self = try Role(rawValue: decoder.singleValueContainer().decode(String.self)) ?? .choice }
        }

        public var id: String
        public var label: String
        public var detail: String
        public var role: Role

        public init(id: String, label: String, detail: String = "", role: Role) {
            (self.id, self.label, self.detail, self.role) = (id, label, detail, role)
        }

        public init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decode(String.self, forKey: .id)
            label = try values.decode(String.self, forKey: .label)
            detail = try values.decodeIfPresent(String.self, forKey: .detail) ?? ""
            role = try values.decode(Role.self, forKey: .role)
        }
    }

    public var id: String
    /// "Run this command?" or the agent's own question.
    public var title: String
    /// Exactly what would happen: the command or the paths.
    public var subject: String
    public var kind: ToolCall.Kind
    public var changes: [FileChange]
    public var options: [Option]
    /// What is asked for is a value, and not a yes. It goes into the host's vault and never into the thread.
    public var secret: Needed?

    public struct Needed: Sendable, Hashable, Codable {
        public var name: String
        /// The only hosts that it will be sent to.
        public var hosts: [String]
        /// There is one with this name already.
        public var replaces: Bool?

        public init(name: String, hosts: [String], replaces: Bool? = nil) { (self.name, self.hosts, self.replaces) = (name, hosts, replaces) }
    }

    public init(id: String, title: String, subject: String = "", kind: ToolCall.Kind, changes: [FileChange] = [], options: [Option], secret: Needed? = nil) {
        (self.id, self.title, self.subject, self.kind, self.changes, self.options, self.secret) = (id, title, subject, kind, changes, options, secret)
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        title = try values.decode(String.self, forKey: .title)
        subject = try values.decodeIfPresent(String.self, forKey: .subject) ?? ""
        kind = try values.decode(ToolCall.Kind.self, forKey: .kind)
        changes = try values.decodeIfPresent([FileChange].self, forKey: .changes) ?? []
        options = try values.decode([Option].self, forKey: .options)
        secret = try values.decodeIfPresent(Needed.self, forKey: .secret)
    }

    /// Whether it asks for permission, or for something only the person knows.
    public var isPermission: Bool { !options.contains { $0.role == .choice } }
}

public struct Usage: Sendable, Hashable, Codable {
    public var contextUsed: Int?
    public var contextSize: Int?
    public var outputTokens: Int?

    public init(contextUsed: Int? = nil, contextSize: Int? = nil, outputTokens: Int? = nil) {
        (self.contextUsed, self.contextSize, self.outputTokens) = (contextUsed, contextSize, outputTokens)
    }

    /// A report has only what changed.
    public func updated(by new: Usage) -> Usage {
        Usage(contextUsed: new.contextUsed ?? contextUsed, contextSize: new.contextSize ?? contextSize, outputTokens: new.outputTokens ?? outputTokens)
    }
}

public enum Event: Sendable, Equatable {
    // About the session.
    case starting
    case ready(SessionInfo)
    case unavailable(String)
    case info(SessionInfo)
    case title(String)
    case usage(Usage)

    // A run, from the prompt to exactly one of finished, stopped and failed.
    case prompt(run: String, String)
    case running(run: String)
    case text(String)
    /// The next text starts a new passage, so it shouldn't be glued to the last one.
    case textBreak
    case thought(String)
    case tool(ToolUpdate)
    case plan([PlanStep])
    case request(Approval)
    case answered(request: String, option: String)
    /// The agent no longer waits for this request.
    case requestClosed(String)
    /// Something worth knowing that doesn't end the run, such as a retry.
    case notice(String)
    case finished
    case stopped
    case failed(String)
}

extension Event: Decodable {
    private enum Keys: String, CodingKey { case kind, text, run, id, info, tool, plan, request, usage }

    struct Unknown: Error { let kind: String }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: Keys.self)
        let kind = try values.decode(String.self, forKey: .kind)
        func text() throws -> String { try values.decodeIfPresent(String.self, forKey: .text) ?? "" }
        func run() throws -> String { try values.decode(String.self, forKey: .run) }
        func info() throws -> SessionInfo { try values.decodeIfPresent(SessionInfo.self, forKey: .info) ?? SessionInfo() }
        self = switch kind {
        case "starting": .starting
        case "ready": try .ready(info())
        case "unavailable": try .unavailable(text())
        case "info": try .info(info())
        case "title": try .title(text())
        case "usage": try .usage(values.decode(Usage.self, forKey: .usage))
        case "prompt": try .prompt(run: run(), text())
        case "running": try .running(run: run())
        case "text": try .text(text())
        case "break": .textBreak
        case "thought": try .thought(text())
        case "tool": try .tool(values.decode(ToolUpdate.self, forKey: .tool))
        case "plan": try .plan(values.decodeIfPresent([PlanStep].self, forKey: .plan) ?? [])
        case "request": try .request(values.decode(Approval.self, forKey: .request))
        case "answered": try .answered(request: values.decode(String.self, forKey: .id), option: text())
        case "requestClosed": try .requestClosed(values.decode(String.self, forKey: .id))
        case "notice": try .notice(text())
        case "finished": .finished
        case "stopped": .stopped
        case "failed": try .failed(text())
        default: throw Unknown(kind: kind)
        }
    }
}

/// An event in a host's journal. Numbers start at 1 and have no gaps.
public struct Entry: Sendable, Equatable, Decodable {
    public var seq: UInt64
    public var at: Date
    /// Nil if a newer host sent something this app doesn't know. It still counts.
    public var event: Event?

    public init(seq: UInt64, at: Date, event: Event?) { (self.seq, self.at, self.event) = (seq, at, event) }

    private enum Keys: CodingKey { case seq, at }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: Keys.self)
        seq = try values.decode(UInt64.self, forKey: .seq)
        at = try Date(timeIntervalSince1970: Double(values.decode(Int64.self, forKey: .at)) / 1000)
        do { event = try Event(from: decoder) } catch is Event.Unknown { event = nil }
    }
}

public struct Problem: LocalizedError, Sendable, Equatable {
    public var message: String
    /// What the server said, if one did.
    public var status: Int?
    public var code: String?

    public init(_ message: String, status: Int? = nil, code: String? = nil) { (self.message, self.status, self.code) = (message, status, code) }
    public var errorDescription: String? { message }
}
