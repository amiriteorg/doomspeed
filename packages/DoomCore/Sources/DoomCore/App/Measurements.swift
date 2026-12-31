import Foundation
import OSLog
import Synchronization

/// How long things took on this phone, since the app was opened. Nothing is sent anywhere.
public final class Measurements: Sendable {
    public enum Kind: String, CaseIterable, Sendable {
        case launch = "Launch to composer"
        case prompt = "Send to prompt on screen"
        case instant = "Answer while typing"
        case apply = "New text into the thread"
        case open = "Open a thread"
        case stop = "Stop to feedback"

        /// What it should take at most, from the project goals. For 95 of 100 times.
        public var goal: Duration {
            switch self {
            case .launch: .milliseconds(800)
            case .prompt, .stop: .milliseconds(50)
            case .instant, .open: .milliseconds(100)
            case .apply: .milliseconds(30)
            }
        }
    }

    public struct Summary: Sendable, Identifiable {
        public var kind: Kind
        public var count: Int
        public var half, most: Duration
        public var id: Kind { kind }
    }

    private let values = Mutex<[Kind: [Duration]]>([:])
    private static let signposts = OSSignposter(subsystem: "app.doomspeed", category: "speed")

    public init() {}

    public func record(_ kind: Kind, _ duration: Duration) {
        values.withLock { values in
            values[kind, default: []].append(duration)
            // The last ones are what counts.
            if values[kind]!.count > 2000 { values[kind]!.removeFirst(1000) }
        }
    }

    public func measure<T>(_ kind: Kind, _ work: () throws -> T) rethrows -> T {
        let state = Self.signposts.beginInterval("work", "\(kind.rawValue)"), start = ContinuousClock.now
        defer {
            record(kind, .now - start)
            Self.signposts.endInterval("work", state)
        }
        return try work()
    }

    public var summaries: [Summary] {
        values.withLock { values in
            Kind.allCases.compactMap { kind in
                guard let sorted = values[kind]?.sorted(), !sorted.isEmpty else { return nil }
                return Summary(kind: kind, count: sorted.count, half: sorted[sorted.count / 2], most: sorted[min(sorted.count - 1, sorted.count * 95 / 100)])
            }
        }
    }
}
