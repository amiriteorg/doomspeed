import Foundation

// What the four interfaces want to be sent, and what their streams mean. No network in here, so all of it can be tested.

struct ModelRequest: Sendable {
    var provider: Provider
    var key: String?
    var model: Model
    var messages: [Message]
    /// Asks for a summary of the reasoning, so that a long wait has something to show.
    var showsReasoning = true
}

extension Provider {
    private func request(_ path: String, key: String?) -> URLRequest {
        var request = URLRequest(url: base.appending(path: path), timeoutInterval: 600)
        guard let key, !key.isEmpty else { return request }
        switch dialect {
        case .chat, .responses: request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        case .messages: request.setValue(key, forHTTPHeaderField: "x-api-key")
        // Not in the address, where it would end up in logs.
        case .gemini: request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        }
        return request
    }

    func modelsRequest(key: String?) -> URLRequest {
        var request = request("models", key: key)
        request.timeoutInterval = 20
        switch dialect {
        case .messages:
            request.setValue(Self.anthropicVersion, forHTTPHeaderField: "anthropic-version")
            request.url?.append(queryItems: [URLQueryItem(name: "limit", value: "100")])
        case .gemini: request.url?.append(queryItems: [URLQueryItem(name: "pageSize", value: "200")])
        case .chat, .responses: break
        }
        return request
    }

    static let anthropicVersion = "2026-10-21"

    func answerRequest(_ wanted: ModelRequest) -> URLRequest {
        let messages = wanted.messages.map { ["role": $0.role.rawValue, "content": $0.text] }
        var request: URLRequest, body: [String: Any]
        switch dialect {
        case .chat:
            request = self.request("chat/completions", key: wanted.key)
            body = ["model": wanted.model.id, "stream": true, "messages": messages]
            // Mistral always reports usage and refuses fields it doesn't know.
            if id != "mistral" { body["stream_options"] = ["include_usage": true] }
        case .responses:
            request = self.request("responses", key: wanted.key)
            // Nothing is kept on the server. The phone sends what the model needs to know.
            body = ["model": wanted.model.id, "stream": true, "store": false, "input": messages]
            if wanted.showsReasoning { body["reasoning"] = ["summary": "auto"] }
        case .messages:
            request = self.request("messages", key: wanted.key)
            request.setValue(Self.anthropicVersion, forHTTPHeaderField: "anthropic-version")
            body = [
                "model": wanted.model.id, "stream": true, "messages": messages,
                "max_tokens": min(wanted.model.limit ?? 64_000, 64_000), "cache_control": ["type": "ephemeral"],
            ]
            // Without this the reasoning arrives empty, and the wait looks like a stall.
            if wanted.model.reasons == true { body["thinking"] = ["type": "adaptive", "display": "summarized"] }
        case .gemini:
            request = self.request("models/\(wanted.model.id):streamGenerateContent", key: wanted.key)
            request.url?.append(queryItems: [URLQueryItem(name: "alt", value: "sse")])
            body = ["contents": wanted.messages.map { ["role": $0.role == .user ? "user" : "model", "parts": [["text": $0.text]]] as [String: Any] }]
            if wanted.model.reasons == true { body["generationConfig"] = ["thinkingConfig": ["includeThoughts": true]] }
        }
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes, .sortedKeys])
        return request
    }

    /// The models that can hold a conversation, in the order in which the provider lists them.
    func models(in data: Data) -> [Model] {
        guard let body = JSON(data: data) else { return [] }
        if dialect == .gemini {
            return body["models"].array.compactMap { model in
                guard let name = model["name"].string, model["supportedGenerationMethods"].array.contains(where: { $0.string == "generateContent" }) else { return nil }
                let id = name.hasPrefix("models/") ? String(name.dropFirst(7)) : name
                return Self.talks(id) ? Model(id: id, name: model["displayName"].string ?? id, limit: model["outputTokenLimit"].int, reasons: model["thinking"].bool) : nil
            }
        }
        // The list for a ChatGPT plan has a form of its own.
        if body["models"].exists {
            return body["models"].array.compactMap { model in
                guard let id = model["slug"].string, model["visibility"].string == "list" else { return nil }
                return Model(id: id, name: model["display_name"].string ?? id, detail: model["description"].string ?? "", reasons: true)
            }
        }
        var list = body["data"].exists ? body["data"].array : body.array
        if id == "openai" { list.sort { ($0["created"].int ?? 0) > ($1["created"].int ?? 0) } }
        return list.compactMap { model in
            guard let id = model["id"].string, Self.talks(id), model["capabilities"]["completion_chat"].bool != false,
                  model["type"].string.map({ ["chat", "model", "language", "code"].contains($0) }) ?? true else { return nil }
            let output = model["architecture"]["output_modalities"].array
            guard output.isEmpty || output.contains(where: { $0.string == "text" }) else { return nil }
            let adaptive = model["capabilities"]["thinking"]["types"]["adaptive"]["supported"].bool
            return Model(
                id: id, name: model["display_name"].string ?? model["name"].string ?? id,
                limit: model["max_tokens"].int, reasons: dialect == .responses ? Self.isReasoning(id) : adaptive
            )
        }
    }

    /// Lists also have models for speech, pictures and search. They answer with an error.
    private static func talks(_ id: String) -> Bool {
        let id = id.lowercased()
        return !["embed", "whisper", "tts", "audio", "realtime", "transcribe", "moderation", "dall-e", "-image", "imagen", "veo", "sora", "rerank", "babbage", "davinci", "-instruct-0", "gpt-image", "aqa"]
            .contains { id.contains($0) }
    }

    /// OpenAI's list doesn't say it. A wrong guess costs one refused request.
    static func isReasoning(_ id: String) -> Bool {
        guard !id.contains("chat") else { return false }
        if id.hasPrefix("gpt-"), let generation = id.dropFirst(4).first?.wholeNumberValue { return generation >= 5 }
        return id.hasPrefix("o") && id.dropFirst().first?.isNumber == true
    }

    func problem(_ status: Int, _ data: Data) -> Problem {
        let body = JSON(data: data)
        // Google wraps its errors in a list when it streams.
        let error = body.map { $0[0]["error"].exists ? $0[0]["error"] : $0["error"] } ?? JSON(nil)
        return problem(status, message: error["message"].string ?? error.string ?? body?["message"].string ?? body?["detail"].string, code: error["code"].string ?? error["type"].string, field: error["param"].string)
    }

    func problem(_ status: Int?, message: String?, code: String?, field: String? = nil) -> Problem {
        let text: String = switch (code, status) {
        case ("subscription_sharing_usage_limit_exceeded"?, _): "You reached a usage limit. It may be the one of your ChatGPT plan, or one that you set for doomspeed."
        case ("subscription_sharing_user_not_eligible"?, _): "This ChatGPT account can’t be used in other apps."
        case ("subscription_sharing_usage_unavailable"?, _): "ChatGPT can’t check your plan at the moment. Try again later."
        case (_, 401?), (_, 403?): self == .chatGPT ? "ChatGPT no longer accepts this sign-in. Continue with ChatGPT again." : message.map { "\(name) refused the key: \($0)" } ?? "\(name) didn’t accept the key."
        case (_, 429?): message ?? "\(name) is limiting requests. Wait a moment."
        case (_, 503?), (_, 529?): message ?? "\(name) is overloaded."
        default: message ?? status.map { "\(name) answered with error \($0)." } ?? "\(name) reported an error without a reason."
        }
        return Problem(text, status: status, code: field == "reasoning.summary" ? "reasoning" : code)
    }
}

/// Reads the stream of one answer.
struct AnswerReader {
    let provider: Provider
    /// Whether the model said that it is done. A stream that ends before that was cut off.
    private(set) var isComplete = false
    private var summary: Int?

    init(_ provider: Provider) { self.provider = provider }

    mutating func read(_ data: Data) throws -> [Event] {
        guard let event = JSON(data: data) else {
            if data == Data("[DONE]".utf8) { isComplete = true }
            return []
        }
        switch provider.dialect {
        case .chat: return try chat(event)
        case .responses: return try responses(event)
        case .messages: return try messages(event)
        case .gemini: return try gemini(event)
        }
    }

    private static let cutOff = Event.notice("The answer reached the model’s length limit.")

    private func fail(_ error: JSON) -> Problem {
        provider.problem(error["status"].int, message: error["message"].string ?? error.string, code: error["code"].string ?? error["type"].string)
    }

    private mutating func chat(_ event: JSON) throws -> [Event] {
        if event["error"].exists { throw fail(event["error"]) }
        let choice = event["choices"][0], delta = choice["delta"], usage = event["usage"]
        var events: [Event] = []
        if let thought = delta["reasoning_content"].string ?? delta["reasoning"].string, !thought.isEmpty { events.append(.thought(thought)) }
        if let text = delta["content"].string, !text.isEmpty { events.append(.text(text)) }
        if let text = delta["refusal"].string, !text.isEmpty { events.append(.text(text)) }
        if let reason = choice["finish_reason"].string {
            isComplete = true
            if reason == "length" { events.append(Self.cutOff) }
            if reason == "content_filter" { throw Problem("\(provider.name)’s content filter stopped the answer.") }
        }
        if let tokens = usage["completion_tokens"].int { events.append(.usage(Usage(contextUsed: usage["total_tokens"].int, outputTokens: tokens))) }
        return events
    }

    private mutating func responses(_ event: JSON) throws -> [Event] {
        switch event["type"].string {
        case "response.output_text.delta", "response.refusal.delta": return [.text(event["delta"].string ?? "")]
        case "response.output_item.added": return event["item"]["type"].string == "message" ? [.textBreak] : []
        case "response.reasoning_summary_text.delta":
            // Each part of the summary is a paragraph.
            let part = event["summary_index"].int, isNext = summary != nil && summary != part
            summary = part
            return [.thought((isNext ? "\n\n" : "") + (event["delta"].string ?? ""))]
        case "response.completed", "response.incomplete":
            isComplete = true
            let usage = event["response"]["usage"], reason = event["response"]["incomplete_details"]["reason"].string
            var events: [Event] = []
            if let tokens = usage["output_tokens"].int { events.append(.usage(Usage(contextUsed: usage["input_tokens"].int.map { $0 + tokens }, outputTokens: tokens))) }
            if reason == "max_output_tokens" { events.append(Self.cutOff) }
            if reason == "content_filter" { throw Problem("\(provider.name)’s content filter stopped the answer.") }
            return events
        case "response.failed": throw fail(event["response"]["error"])
        case "error": throw fail(event["error"].exists ? event["error"] : event)
        default: return []
        }
    }

    private mutating func messages(_ event: JSON) throws -> [Event] {
        let delta = event["delta"]
        switch event["type"].string {
        case "error": throw fail(event["error"])
        case "message_start":
            let usage = event["message"]["usage"]
            let input = [usage["input_tokens"], usage["cache_read_input_tokens"], usage["cache_creation_input_tokens"]].compactMap(\.int).reduce(0, +)
            return [.usage(Usage(contextUsed: input))]
        case "content_block_start": return event["content_block"]["type"].string == "text" ? [.textBreak] : []
        case "content_block_delta":
            if let text = delta["text"].string, !text.isEmpty { return [.text(text)] }
            if let thought = delta["thinking"].string, !thought.isEmpty { return [.thought(thought)] }
            return []
        case "message_delta":
            var events: [Event] = []
            if let tokens = event["usage"]["output_tokens"].int { events.append(.usage(Usage(outputTokens: tokens))) }
            switch delta["stop_reason"].string {
            case "refusal": throw Problem(delta["stop_details"]["explanation"].string ?? "The model declined to answer this.")
            case "max_tokens", "model_context_window_exceeded": events.append(Self.cutOff)
            default: break
            }
            return events
        case "message_stop":
            isComplete = true
            return []
        default: return []
        }
    }

    private mutating func gemini(_ event: JSON) throws -> [Event] {
        if event["error"].exists { throw fail(event["error"]) }
        if let reason = event["promptFeedback"]["blockReason"].string { throw Problem("Google didn’t let the model answer this (\(reason.lowercased())).") }
        let candidate = event["candidates"][0], usage = event["usageMetadata"]
        var events: [Event] = candidate["content"]["parts"].array.compactMap { part in
            guard let text = part["text"].string, !text.isEmpty else { return nil }
            return part["thought"].bool == true ? .thought(text) : .text(text)
        }
        if let used = usage["totalTokenCount"].int { events.append(.usage(Usage(contextUsed: used, outputTokens: usage["candidatesTokenCount"].int))) }
        if let reason = candidate["finishReason"].string {
            isComplete = true
            switch reason {
            case "STOP": break
            case "MAX_TOKENS": events.append(Self.cutOff)
            default: throw Problem("Google stopped the answer (\(reason.lowercased().replacingOccurrences(of: "_", with: " "))).")
            }
        }
        return events
    }
}
