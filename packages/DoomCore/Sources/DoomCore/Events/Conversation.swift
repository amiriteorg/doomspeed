import Foundation

/// Who answers in a thread. It is fixed once something was sent, because another agent can't read this one's session.
public enum Route: Sendable, Hashable, Codable {
    /// A model that the phone talks to itself.
    case model(provider: String, model: String?)
    /// An agent that a worker runs, behind a host.
    case agent(AgentRoute)
}

public struct AgentRoute: Sendable, Hashable, Codable {
    /// The id under which this phone knows the host.
    public var host: String
    public var worker: String
    public var agent: String
    public var folder: String?
    public var model: String?
    public var access: Access

    public init(host: String, worker: String, agent: String, folder: String? = nil, model: String? = nil, access: Access = .ask) {
        (self.host, self.worker, self.agent, self.folder, self.model, self.access) = (host, worker, agent, folder, model, access)
    }
}

/// A thread as it is listed and stored, without its turns.
public struct ThreadInfo: Sendable, Equatable, Codable, Identifiable {
    /// Also the session's id on the host.
    public let id: String
    public var title = ""
    public var route: Route?
    public var created: Date
    public var updated: Date
    /// The last entry of the host's journal that is stored here.
    public var synced: UInt64 = 0
    public var draft = ""
    /// Prompts that wait until the run is over.
    public var queue: [String]?

    public init(id: String = ThreadInfo.newID(), title: String = "", route: Route?, created: Date) {
        (self.id, self.title, self.route, self.created, updated) = (id, title, route, created, created)
    }

    /// Lowercase, because it is a part of addresses and file names on the host.
    public static func newID() -> String { UUID().uuidString.lowercased() }
}

/// A thread with its turns, and the only code that changes them.
public struct Conversation: Sendable, Equatable {
    public var info: ThreadInfo
    public var turns: [Turn]
    /// What the agent says about itself. The host says it again, so it isn't stored.
    public var session = SessionInfo()
    public var agentIsReady = false
    public var problem: String?

    public init(info: ThreadInfo, turns: [Turn] = []) { (self.info, self.turns) = (info, turns) }

    public var isBusy: Bool { turns.last.map { !$0.status.isOver } ?? false }

    public enum Outcome: Equatable, Sendable {
        /// The turn that changed, if one did.
        case applied(turn: Int?)
        case known
        /// Something is missing in between. The stream has to start over after `synced`.
        case gap
    }

    /// Takes the next entry of the host's journal. One that comes twice changes nothing.
    @discardableResult
    public mutating func apply(_ entry: Entry, source: String) -> Outcome {
        guard entry.seq > info.synced else { return .known }
        guard entry.seq == info.synced + 1 else { return .gap }
        info.synced = entry.seq
        guard let event = entry.event else { return .applied(turn: nil) }
        if case .prompt(let run, let text) = event {
            if let index = turns.firstIndex(where: { $0.id == run }) {
                // The run starts here, whatever this phone thought before. From now on the host's clock counts.
                turns[index] = Turn(id: run, prompt: text, source: turns[index].source, status: .queued, sent: entry.at)
                return .applied(turn: index)
            }
            // Another phone asked this.
            turns.append(Turn(id: run, prompt: text, source: source, status: .queued, sent: entry.at))
            if info.title.isEmpty { info.title = Self.title(for: text) }
            return .applied(turn: turns.count - 1)
        }
        return apply(event, at: entry.at)
    }

    @discardableResult
    public mutating func apply(_ event: Event, at now: Date) -> Outcome {
        switch event {
        case .starting: (agentIsReady, problem) = (false, nil)
        case .ready(let new):
            (agentIsReady, problem) = (true, nil)
            merge(new)
        case .unavailable(let reason): (agentIsReady, problem) = (false, reason)
        case .info(let new): merge(new)
        case .title(let title): if !title.isEmpty { info.title = title }
        default:
            // A turn that this phone hasn't handed over yet isn't what the host talks about.
            guard let index = turns.lastIndex(where: { !$0.status.isOver && $0.status != .sending }) else { return .applied(turn: nil) }
            turns[index].apply(event, at: now)
            return .applied(turn: index)
        }
        return .applied(turn: nil)
    }

    private mutating func merge(_ new: SessionInfo) {
        if let id = new.id { session.id = id }
        if !new.models.isEmpty { session.models = new.models }
        if let current = new.current { session.current = current }
    }

    /// The first line of what was asked, until the agent has a better one.
    public static func title(for prompt: String) -> String {
        String(prompt.split(whereSeparator: \.isNewline).first?.trimmingCharacters(in: .whitespaces).prefix(80) ?? "")
    }

    /// What a model without a memory of its own needs to know: every earlier prompt that got an answer.
    public var history: [Message] {
        turns.filter { $0.status.isOver }.flatMap { turn -> [Message] in
            let answer = turn.instant?.plainText ?? turn.answer
            return answer.isEmpty ? [] : [Message(.user, turn.prompt), Message(.assistant, answer)]
        }
    }
}

public struct Message: Sendable, Equatable {
    public enum Role: String, Sendable { case user, assistant }
    public var role: Role
    public var text: String

    public init(_ role: Role, _ text: String) { (self.role, self.text) = (role, text) }
}
