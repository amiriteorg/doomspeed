import Synchronization

/// Hands over all that has arrived since the last time, in however many pieces it came.
///
/// Whoever reads slower than the network writes gets more at once, and never falls behind.
public struct Arrivals<Item: Sendable>: AsyncSequence, Sendable {
    final class Writer: Sendable {
        private let items = Mutex<[Item]>([])
        private let news: AsyncThrowingStream<Void, any Error>.Continuation

        fileprivate init(_ news: AsyncThrowingStream<Void, any Error>.Continuation) { self.news = news }

        func add(_ new: [Item]) {
            guard !new.isEmpty else { return }
            items.withLock { $0 += new }
            news.yield()
        }

        fileprivate func take() -> [Item] { items.withLock { items in defer { items = [] }; return items } }
    }

    public struct AsyncIterator: AsyncIteratorProtocol {
        fileprivate var news: AsyncThrowingStream<Void, any Error>.AsyncIterator
        fileprivate let writer: Writer
        fileprivate let pace: Duration?
        private var last: ContinuousClock.Instant?

        fileprivate init(_ arrivals: Arrivals) { (news, writer, pace) = (arrivals.news.makeAsyncIterator(), arrivals.writer, arrivals.pace) }

        public mutating func next(isolation actor: isolated (any Actor)? = #isolation) async throws -> [Item]? {
            // Whoever is stopped while waiting here still gets what has come by then.
            if let pace, let last { try? await Task.sleep(until: last + pace) }
            while try await news.next(isolation: actor) != nil {
                let items = writer.take()
                guard !items.isEmpty else { continue }
                last = .now
                return items
            }
            return nil
        }
    }

    private let news: AsyncThrowingStream<Void, any Error>
    private let writer: Writer
    private var pace: Duration?

    /// The work ends with the loop over what it adds. What it added before an error comes before the error.
    init(_ work: @escaping @Sendable (Writer) async throws -> Void) {
        // One sign is enough: whoever sees it takes everything.
        let (news, continuation) = AsyncThrowingStream<Void, any Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let writer = Writer(continuation)
        let task = Task {
            do {
                try await work(writer)
                continuation.finish()
            } catch { continuation.finish(throwing: error) }
        }
        continuation.onTermination = { _ in task.cancel() }
        (self.news, self.writer) = (news, writer)
    }

    /// Hands over at most once in this time. The first doesn't wait.
    func every(_ pace: Duration) -> Self {
        var arrivals = self
        arrivals.pace = pace
        return arrivals
    }

    public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(self) }
}
