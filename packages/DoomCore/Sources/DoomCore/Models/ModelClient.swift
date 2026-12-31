import Foundation
import Synchronization

/// Talks to model providers without anything in between.
public final class ModelClient: Sendable {
    private let http = HTTP()
    /// Models that refused to show their reasoning.
    private let quiet = Mutex<Set<String>>([])

    public init() {}

    /// Asking for the models also checks the key and opens the connection that the first prompt will use.
    public func models(of provider: Provider, key: String?) async throws -> [Model] {
        let (data, status) = try await http.load(provider.modelsRequest(key: key), from: provider.name)
        guard status == 200 else { throw provider.problem(status, data) }
        let models = provider.models(in: data)
        guard !models.isEmpty else { throw Problem("\(provider.name) listed no models that can hold a conversation.") }
        return models
    }

    /// Asks once. A request that a provider may have charged for is never repeated. Ending the loop over the answer
    /// cancels the request.
    public func answer(_ messages: [Message], from model: Model, of provider: Provider, key: String?) -> Arrivals<Event> {
        Arrivals { [self] arrivals in
            let id = "\(provider.id) \(model.id)"
            var request = ModelRequest(provider: provider, key: key, model: model, messages: messages)
            request.showsReasoning = model.reasons != false && !quiet.withLock { $0.contains(id) }
            do {
                try await stream(request, to: arrivals)
            } catch let problem as Problem where problem.status == 400 && problem.code == "reasoning" && request.showsReasoning {
                // It was refused before the model saw it.
                quiet.withLock { _ = $0.insert(id) }
                request.showsReasoning = false
                try await stream(request, to: arrivals)
            }
        }
    }

    private func stream(_ request: ModelRequest, to arrivals: Arrivals<Event>.Writer) async throws {
        var reader = AnswerReader(request.provider)
        try await http.stream(request.provider.answerRequest(request), from: request.provider.name, refused: request.provider.problem) { payloads in
            var events: [Event] = []
            // What came before an error is still an answer.
            defer { arrivals.add(events) }
            for payload in payloads { events += try reader.read(payload) }
        }
        guard reader.isComplete else { throw Problem("The connection to \(request.provider.name) ended before the answer did.", code: "lost") }
    }
}
