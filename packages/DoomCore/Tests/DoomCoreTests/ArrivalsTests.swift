import Synchronization
import Testing
@testable import DoomCore

@Suite struct ArrivingInPieces {
    /// Someone who looks up only now and then sees everything at once, in order, and what went wrong only after that.
    @Test func aSlowReaderDoesNotFallBehind() async {
        let arrivals = Arrivals<Int> { arrivals in
            for n in 1...3 { arrivals.add([n]) }
            try await Task.sleep(for: .milliseconds(100))
            for n in 4...2000 { arrivals.add([n]) }
            arrivals.add([])
            throw Problem("The line is gone.")
        }
        var batches: [[Int]] = [], problem: (any Error)?
        do {
            for try await batch in arrivals {
                batches.append(batch)
                try await Task.sleep(for: .milliseconds(300))
            }
        } catch { problem = error }
        #expect(batches.flatMap(\.self) == Array(1...2000))
        #expect(batches.count < 5)
        #expect(problem is Problem)
    }

    @Test(.timeLimit(.minutes(1))) func theWorkEndsWithTheReader() async throws {
        let (ended, end) = AsyncStream<Void>.makeStream()
        func readOnce() async throws -> Int? {
            let arrivals = Arrivals<Int> { arrivals in
                defer { end.yield() }
                arrivals.add([1])
                try await Task.sleep(for: .seconds(3600))
            }
            for try await batch in arrivals { return batch.first }
            return nil
        }
        #expect(try await readOnce() == 1)
        for await _ in ended { break }
    }
}
