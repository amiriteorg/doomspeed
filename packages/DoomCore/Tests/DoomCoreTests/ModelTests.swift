import Foundation
import Synchronization
import Testing
@testable import DoomCore

/// What each interface sends for the same answer: a thought, "Hello Wörld", and how much it cost.
private let samples: [Provider.Dialect: String] = [
    .chat: """
    data: {"choices":[{"delta":{"role":"assistant","content":""}}]}

    data: {"choices":[{"delta":{"reasoning_content":"Greet."}}]}

    : keep-alive

    data: {"choices":[{"delta":{"content":"Hello "}}]}

    data: {"choices":[{"delta":{"content":"Wörld"}}]}

    data: {"choices":[{"delta":{},"finish_reason":"stop"}]}

    data: {"choices":[],"usage":{"prompt_tokens":5,"completion_tokens":7,"total_tokens":12}}

    data: [DONE]


    """,
    .responses: """
    event: response.created
    data: {"type":"response.created","response":{"id":"r"}}

    event: response.output_item.added
    data: {"type":"response.output_item.added","item":{"type":"reasoning"}}

    event: response.reasoning_summary_text.delta
    data: {"type":"response.reasoning_summary_text.delta","summary_index":0,"delta":"Greet."}

    event: response.output_item.added
    data: {"type":"response.output_item.added","item":{"type":"message"}}

    event: response.output_text.delta
    data: {"type":"response.output_text.delta","delta":"Hello "}

    event: response.output_text.delta
    data: {"type":"response.output_text.delta","delta":"Wörld"}

    event: response.completed
    data: {"type":"response.completed","response":{"usage":{"input_tokens":5,"output_tokens":7}}}


    """,
    .messages: """
    event: message_start
    data: {"type":"message_start","message":{"usage":{"input_tokens":2,"cache_read_input_tokens":3,"output_tokens":1}}}

    event: content_block_start
    data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}

    event: content_block_delta
    data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"Greet."}}

    event: ping
    data: {"type":"ping"}

    event: content_block_start
    data: {"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}

    event: content_block_delta
    data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"Hello "}}

    event: content_block_delta
    data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"Wörld"}}

    event: message_delta
    data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":7}}

    event: message_stop
    data: {"type":"message_stop"}


    """,
    .gemini: """
    data: {"candidates":[{"content":{"parts":[{"text":"Greet.","thought":true}],"role":"model"}}]}\r
    \r
    data: {"candidates":[{"content":{"parts":[{"text":"Hello "}],"role":"model"}}]}\r
    \r
    data: {"candidates":[{"content":{"parts":[{"text":"Wörld"}],"role":"model"},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":5,"candidatesTokenCount":7,"totalTokenCount":12}}\r
    \r

    """,
]

private func provider(_ dialect: Provider.Dialect, at base: URL = URL(string: "https://example.com/v1")!) -> Provider {
    Provider(id: "test", name: "Test", base: base, dialect: dialect)
}

@Suite struct Dialects {
    private func turn(_ dialect: Provider.Dialect, _ stream: Data, pieces size: Int) throws -> (Turn, Bool) {
        var parser = EventStreamParser(), reader = AnswerReader(provider(dialect))
        var turn = Turn(id: "run-0001", prompt: "p", source: "Test", status: .running, sent: Date())
        for start in stride(from: 0, to: stream.count, by: size) {
            for payload in parser.append(stream[start..<min(start + size, stream.count)]) {
                for event in try reader.read(payload) { turn.apply(event, at: Date()) }
            }
        }
        return (turn, reader.isComplete)
    }

    @Test(arguments: [Provider.Dialect.chat, .responses, .messages, .gemini])
    func answersAreTheSameHoweverTheNetworkCutsThem(_ dialect: Provider.Dialect) throws {
        let stream = Data(samples[dialect]!.utf8)
        for size in Array(1...40) + [97, stream.count] {
            let (turn, isComplete) = try turn(dialect, stream, pieces: size)
            #expect(turn.parts == [.thought("Greet."), .text(MarkdownStream("Hello Wörld"))], "\(dialect) in pieces of \(size)")
            #expect(turn.usage == Usage(contextUsed: dialect == .messages ? 5 : 12, outputTokens: 7) && isComplete)
        }
    }

    /// An answer that stops half-way must not look like a whole one.
    @Test(arguments: [Provider.Dialect.chat, .responses, .messages, .gemini])
    func aStreamThatEndsEarlyIsNotComplete(_ dialect: Provider.Dialect) throws {
        let whole = samples[dialect]!, cut = whole.range(of: "Wörld")!.lowerBound
        #expect(try !turn(dialect, Data(whole[..<cut].utf8), pieces: 50).1)
    }

    @Test func whatStopsAnAnswerIsSaid() {
        func problem(_ dialect: Provider.Dialect, _ payload: String) -> String? {
            var reader = AnswerReader(provider(dialect))
            do { _ = try reader.read(Data(payload.utf8)); return nil } catch { return error.localizedDescription }
        }
        #expect(problem(.messages, #"{"type":"message_delta","delta":{"stop_reason":"refusal","stop_details":{"explanation":"Not that."}}}"#) == "Not that.")
        #expect(problem(.messages, #"{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#) == "Overloaded")
        #expect(problem(.responses, #"{"type":"response.failed","response":{"error":{"code":"subscription_sharing_usage_limit_exceeded","message":"x"}}}"#)?.hasPrefix("You reached a usage limit.") == true)
        #expect(problem(.chat, #"{"error":{"message":"No credits","code":402}}"#) == "No credits")
        #expect(problem(.gemini, #"{"promptFeedback":{"blockReason":"SAFETY"}}"#) == "Google didn’t let the model answer this (safety).")
        #expect(problem(.gemini, #"{"candidates":[{"finishReason":"PROHIBITED_CONTENT"}]}"#) == "Google stopped the answer (prohibited content).")
    }

    @Test func requests() throws {
        let messages = [Message(.user, "a"), Message(.assistant, "b"), Message(.user, "c")]
        func sent(_ provider: Provider, _ model: Model) throws -> (URLRequest, JSON) {
            let request = provider.answerRequest(ModelRequest(provider: provider, key: "secret-key", model: model, messages: messages))
            return try (request, #require(JSON(data: request.httpBody ?? Data())))
        }
        let (claude, claudeBody) = try sent(Provider.known.first { $0.id == "anthropic" }!, Model(id: "claude-opus-5-5", name: "", limit: 128_000, reasons: true))
        #expect(claude.url?.absoluteString == "https://api.anthropic.com/v1/messages" && claude.value(forHTTPHeaderField: "x-api-key") == "secret-key")
        #expect(claude.value(forHTTPHeaderField: "anthropic-version") == "2026-10-21")
        #expect(claudeBody["max_tokens"].int == 64_000 && claudeBody["thinking"]["type"].string == "adaptive" && claudeBody["messages"].array.count == 3)
        #expect(!claudeBody["temperature"].exists && !claudeBody["system"].exists)

        let (chat, chatBody) = try sent(.chatGPT, Model(id: "gpt-6.2-sol", name: "", reasons: true))
        #expect(chat.url?.absoluteString == "https://api.openai.com/v1/responses" && chat.value(forHTTPHeaderField: "Authorization") == "Bearer secret-key")
        #expect(Set(chatBody.keys) == ["model", "stream", "store", "input", "reasoning"], "a ChatGPT plan refuses most other fields")
        #expect(chatBody["store"].bool == false && chatBody["input"][1]["role"].string == "assistant")

        let (gemini, geminiBody) = try sent(Provider.known.first { $0.id == "google" }!, Model(id: "gemini-3-pro", name: "", reasons: true))
        #expect(gemini.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models/gemini-3-pro:streamGenerateContent?alt=sse")
        #expect(gemini.value(forHTTPHeaderField: "x-goog-api-key") == "secret-key" && geminiBody["contents"][1]["role"].string == "model")
        for known in Provider.known { #expect(try !sent(known, Model(id: "m", name: "")).0.url!.absoluteString.contains("secret"), "keys in addresses end up in logs") }
    }

    @Test func modelLists() {
        let openAI = Provider.known.first { $0.id == "openai" }!
        let list = #"{"data":[{"id":"gpt-4o","created":1},{"id":"text-embedding-3","created":9},{"id":"gpt-6.2-sol","created":5},{"id":"whisper-1","created":3},{"id":"gpt-image-2","created":7}]}"#
        #expect(openAI.models(in: Data(list.utf8)).map(\.id) == ["gpt-6.2-sol", "gpt-4o"] && openAI.models(in: Data(list.utf8)).map(\.reasons) == [true, false])
        let plan = #"{"models":[{"slug":"gpt-6.2-sol","display_name":"GPT-6.2 Sol","visibility":"list"},{"slug":"internal","display_name":"x","visibility":"hide"}]}"#
        #expect(Provider.chatGPT.models(in: Data(plan.utf8)).map(\.name) == ["GPT-6.2 Sol"])
        let google = #"{"models":[{"name":"models/gemini-3-pro","displayName":"Gemini 3 Pro","supportedGenerationMethods":["generateContent"],"thinking":true},{"name":"models/text-embedding-004","supportedGenerationMethods":["embedContent"]}]}"#
        #expect(Provider.known.first { $0.id == "google" }!.models(in: Data(google.utf8)) == [Model(id: "gemini-3-pro", name: "Gemini 3 Pro", reasons: true)])
        let claude = #"{"data":[{"id":"claude-opus-5-5","display_name":"Claude Opus 5.5","max_tokens":128000,"capabilities":{"thinking":{"types":{"adaptive":{"supported":true}}}}}]}"#
        #expect(Provider.known.first { $0.id == "anthropic" }!.models(in: Data(claude.utf8)) == [Model(id: "claude-opus-5-5", name: "Claude Opus 5.5", limit: 128_000, reasons: true)])
        #expect(provider(.chat).models(in: Data(#"[{"id":"a","type":"chat"},{"id":"b","type":"image"}]"#.utf8)).map(\.id) == ["a"], "some answer with a plain list")
        #expect(Set(Provider.known.map(\.id)).count == Provider.known.count)
    }

    @Test func eventStreamsSplitAnywhere() {
        let stream = Data("event: x\r\ndata: {\"a\":1}\r\n\r\n: ping\ndata:{\"a\":2}\n\ndata: [DONE]\n\n".utf8)
        for size in 1...stream.count {
            var parser = EventStreamParser(), seen: [String] = []
            for start in stride(from: 0, to: stream.count, by: size) {
                seen += parser.append(stream[start..<min(start + size, stream.count)]).map { String(decoding: $0, as: UTF8.self) }
            }
            #expect(seen == [#"{"a":1}"#, #"{"a":2}"#, "[DONE]"], "pieces of \(size)")
        }
    }

    @Test func addresses() throws {
        #expect(try Address.read(" doomspeed.example.com/ ").absoluteString == "https://doomspeed.example.com")
        #expect(try Address.read("192.168.1.4:8080").absoluteString == "http://192.168.1.4:8080")
        #expect(try Address.read("http://studio.local:1234/v1").absoluteString == "http://studio.local:1234/v1")
        for bad in ["", "http://example.com", "http://172.32.0.1", "ftp://x", "https://user:pass@example.com", "http://10.0.0.1.example.com"] {
            #expect(throws: Problem.self, "\(bad)") { try Address.read(bad) }
        }
    }
}

@Suite struct Models {
    private func collect(_ stream: AsyncThrowingStream<[Event], any Error>) async -> (events: [Event], problem: (any Error)?) {
        var events: [Event] = []
        do { for try await some in stream { events += some } } catch { return (events, error) }
        return (events, nil)
    }

    @Test func anAnswerOverTheNetwork() async throws {
        let server = try await TestServer { _ in .init(pieces: samples[.chat]!.split(separator: "\n\n").map { Data("\($0)\n\n".utf8) }, pause: .milliseconds(2)) }
        let (events, problem) = await collect(ModelClient().answer([Message(.user, "hi")], from: Model(id: "m", name: "M"), of: provider(.chat, at: server.url), key: "k"))
        #expect(problem == nil && events.contains(.text("Wörld")))
        #expect(server.requests.count == 1 && server.requests[0].path == "/chat/completions")
    }

    /// The provider may have charged for the part that arrived, so it isn't asked again.
    @Test func aCutLineIsAProblemAndNotRepeated() async throws {
        let server = try await TestServer { _ in .events([#"{"choices":[{"delta":{"content":"Hal"}}]}"#]) }
        let (events, problem) = await collect(ModelClient().answer([Message(.user, "hi")], from: Model(id: "m", name: "M"), of: provider(.chat, at: server.url), key: "k"))
        #expect(events == [.text("Hal")] && (problem as? Problem)?.code == "lost")
        try await Task.sleep(for: .milliseconds(300))
        #expect(server.requests.count == 1)
    }

    @Test func stoppingEndsTheRequest() async throws {
        let server = try await TestServer { _ in .events([#"{"choices":[{"delta":{"content":"a"}}]}"#], stays: true) }
        let task = Task { for try await _ in ModelClient().answer([Message(.user, "hi")], from: Model(id: "m", name: "M"), of: provider(.chat, at: server.url), key: nil) {} }
        try await eventually("request") { server.requests.count == 1 }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        try await eventually("the provider hears about it") { server.hungUp == 1 }
    }

    /// Some models refuse to summarise their reasoning, before they do any work.
    @Test func reasoningIsAskedForOnlyWhereItWorks() async throws {
        let server = try await TestServer { request in
            request.json["reasoning"].exists
                ? .json(["error": ["message": "no", "param": "reasoning.summary", "code": "unsupported_value"]], status: 400)
                : .init(pieces: [Data(samples[.responses]!.utf8)])
        }
        let client = ModelClient(), model = Model(id: "gpt-6", name: "", reasons: true)
        for _ in 0..<2 { #expect(await collect(client.answer([Message(.user, "hi")], from: model, of: provider(.responses, at: server.url), key: "k")).problem == nil) }
        #expect(server.requests.map { $0.json["reasoning"].exists } == [true, false, false])
    }

    @Test func refusalsAreExplained() async throws {
        let server = try await TestServer { _ in .json(["error": ["message": "Incorrect API key"]], status: 401) }
        await #expect(throws: Problem("Test refused the key: Incorrect API key", status: 401)) { try await ModelClient().models(of: provider(.chat, at: server.url), key: "bad") }
        let (_, problem) = await collect(ModelClient().answer([Message(.user, "hi")], from: Model(id: "m", name: "M"), of: provider(.chat, at: server.url), key: "bad"))
        #expect((problem as? Problem)?.status == 401)
    }

    /// A key must not follow a redirect to somewhere else.
    @Test func redirectsAreNotFollowed() async throws {
        let server = try await TestServer { _ in .init(status: 307, pieces: []) }
        _ = await collect(ModelClient().answer([Message(.user, "hi")], from: Model(id: "m", name: "M"), of: provider(.chat, at: server.url), key: "k"))
        #expect(server.requests.count == 1)
    }
}
