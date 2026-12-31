import Foundation
import Synchronization

/// The history on this phone.
///
/// All writes happen in the order in which they were asked for, on one queue. A read waits for the writes before it, so
/// it never sees an older state.
public final class ThreadStore: @unchecked Sendable {
    public struct Hit: Sendable, Equatable, Identifiable {
        public var thread: ThreadInfo
        /// A few words around what was found. Empty if it was the title.
        public var excerpt: String
        public var id: String { thread.id }
    }

    private let queue = DispatchQueue(label: "app.doomspeed.store", qos: .userInitiated)
    private let database: Database
    /// Where a damaged file was put, if there was one.
    public let setAside: URL?
    private let onProblem: @Sendable (any Error) -> Void

    public init(at url: URL, onProblem: @escaping @Sendable (any Error) -> Void = { _ in }) throws {
        self.onProblem = onProblem
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        do {
            database = try Self.open(url)
            setAside = nil
        } catch let failure as Database.Failure where failure.isDamaged {
            // It isn't thrown away. Someone may still be able to read it.
            let place = url.deletingPathExtension().appendingPathExtension("damaged-\(Int(Date().timeIntervalSince1970)).db")
            try FileManager.default.moveItem(at: url, to: place)
            for suffix in ["-wal", "-shm"] { try? FileManager.default.moveItem(atPath: url.path + suffix, toPath: place.path + suffix) }
            database = try Self.open(url)
            setAside = place
        }
    }

    private static func open(_ url: URL) throws -> Database {
        let database = try Database(path: url.path)
        var version: Int64 = 0
        try database.run("PRAGMA user_version") { version = $0.int(0) }
        guard version <= 1 else { throw Problem("This phone’s history was written by a newer doomspeed. Update the app.") }
        if version < 1 {
            try database.together {
                try database.execute("""
                CREATE TABLE threads (id TEXT PRIMARY KEY, updated REAL NOT NULL, title TEXT NOT NULL, info BLOB NOT NULL) WITHOUT ROWID;
                CREATE INDEX threads_updated ON threads (updated DESC);
                CREATE TABLE turns (
                    row INTEGER PRIMARY KEY, thread TEXT NOT NULL REFERENCES threads (id) ON DELETE CASCADE, position INTEGER NOT NULL, body BLOB NOT NULL,
                    UNIQUE (thread, position)
                );
                CREATE VIRTUAL TABLE words USING fts5 (body, tokenize = "unicode61 remove_diacritics 2", prefix = '2 3');
                PRAGMA user_version = 1;
                """)
            }
        }
        return database
    }

    // MARK: Writing

    private func write(_ work: @escaping @Sendable (Database) throws -> Void) {
        queue.async { [self] in
            do { try database.together { try work(database) } } catch { onProblem(error) }
        }
    }

    /// Writes how far the thread is together with the turns that changed since, by their position. If only one of the two
    /// got to the disk, the host's journal would be read on from the wrong place.
    public func save(_ info: ThreadInfo, _ turns: [Int: Turn] = [:]) {
        write { database in
            try Self.save(info, database)
            for (position, turn) in turns {
                var row: Int64 = 0
                try database.run(
                    "INSERT INTO turns (thread, position, body) VALUES (?1, ?2, ?3) ON CONFLICT DO UPDATE SET body = excluded.body RETURNING row",
                    [.text(info.id), .int(Int64(position)), .blob(JSONEncoder().encode(turn))]
                ) { row = $0.int(0) }
                // While an answer arrives, only its text changes. It can be found as soon as it is complete.
                guard turn.status.isOver || turn.status == .sending else { continue }
                try database.run("DELETE FROM words WHERE rowid = ?1", [.int(row)])
                try database.run("INSERT INTO words (rowid, body) VALUES (?1, ?2)", [.int(row), .text(turn.prompt + "\n" + (turn.instant?.plainText ?? turn.answer))])
            }
        }
    }

    private static func save(_ info: ThreadInfo, _ database: Database) throws {
        try database.run(
            "INSERT INTO threads (id, updated, title, info) VALUES (?1, ?2, ?3, ?4) ON CONFLICT DO UPDATE SET updated = excluded.updated, title = excluded.title, info = excluded.info",
            [.text(info.id), .real(info.updated.timeIntervalSince1970), .text(info.title), .blob(JSONEncoder().encode(info))]
        )
    }

    public func delete(_ thread: String) {
        write { database in
            try database.run("DELETE FROM words WHERE rowid IN (SELECT row FROM turns WHERE thread = ?1)", [.text(thread)])
            try database.run("DELETE FROM threads WHERE id = ?1", [.text(thread)])
        }
    }

    // MARK: Reading

    private func read<T>(_ work: (Database) throws -> T) throws -> T { try queue.sync { try work(database) } }

    /// The newest first.
    public func threads(limit: Int = 500) throws -> [ThreadInfo] {
        try read { database in
            var threads: [ThreadInfo] = []
            try database.run("SELECT info FROM threads ORDER BY updated DESC LIMIT ?1", [.int(Int64(limit))]) { try threads.append(JSONDecoder().decode(ThreadInfo.self, from: $0.blob(0))) }
            return threads
        }
    }

    /// The last turns before a position, in order. `position` is where the first of them is.
    public func turns(of thread: String, before position: Int = .max, limit: Int = .max) throws -> (turns: [Turn], position: Int) {
        let (bodies, first) = try read { database in
            var bodies: [Data] = [], first = 0
            try database.run("SELECT body, position FROM turns WHERE thread = ?1 AND position < ?2 ORDER BY position DESC LIMIT ?3", [.text(thread), .int(Int64(position)), .int(Int64(limit))]) {
                bodies.append($0.blob(0))
                first = Int($0.int(1))
            }
            return (bodies, first)
        }
        // Somebody waits for this with a finger on the thread, and a turn of an agent can be long. Every core takes some.
        let turns = Mutex<[Int: Result<Turn, any Error>]>([:])
        DispatchQueue.concurrentPerform(iterations: bodies.count) { index in
            let turn = Result { try JSONDecoder().decode(Turn.self, from: bodies[index]) }
            turns.withLock { $0[index] = turn }
        }
        return try turns.withLock { turns in (try bodies.indices.reversed().map { try turns[$0]!.get() }, first) }
    }

    public func thread(_ id: String) throws -> ThreadInfo? {
        try read { database in
            var info: ThreadInfo?
            try database.run("SELECT info FROM threads WHERE id = ?1", [.text(id)]) { info = try JSONDecoder().decode(ThreadInfo.self, from: $0.blob(0)) }
            return info
        }
    }

    /// Threads with all of these words in a title, a prompt or an answer. The last word may be unfinished.
    public func search(_ text: String, limit: Int = 60) throws -> [Hit] {
        let words = text.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        guard !words.isEmpty else { return [] }
        let query = words.enumerated().map { "\"\($1)\"" + ($0 == words.count - 1 ? "*" : "") }.joined(separator: " ")
        return try read { database in
            var hits: [Hit] = [], known: Set<String> = []
            func add(_ row: Database.Row, _ excerpt: String) throws {
                let info = try JSONDecoder().decode(ThreadInfo.self, from: row.blob(0))
                if known.insert(info.id).inserted { hits.append(Hit(thread: info, excerpt: excerpt)) }
            }
            let title = "%" + text.trimmingCharacters(in: .whitespaces).replacing("\\", with: "\\\\").replacing("%", with: "\\%").replacing("_", with: "\\_") + "%"
            try database.run("SELECT info FROM threads WHERE title LIKE ?1 ESCAPE '\\' ORDER BY updated DESC LIMIT ?2", [.text(title), .int(Int64(limit))]) { try add($0, "") }
            try database.run("""
                SELECT threads.info, snippet(words, 0, '', '', '…', 14) FROM words
                JOIN turns ON turns.row = words.rowid JOIN threads ON threads.id = turns.thread
                WHERE words MATCH ?1 ORDER BY threads.updated DESC, turns.position DESC LIMIT ?2
                """, [.text(query), .int(Int64(limit * 4))]) { try add($0, $0.text(1).replacing("\n", with: " ")) }
            return Array(hits.prefix(limit))
        }
    }

    /// Waits until everything that was asked for so far is on disk.
    public func settle() { queue.sync {} }
}
