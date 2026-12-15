import Foundation

/// Serializes active local AI inference calls so multiple requests do not contend
/// for unified memory on Apple Silicon.
actor InferenceGate {
    static let shared = InferenceGate()

    private var busy = false
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    func withPermit<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        try await acquire()
        defer { release() }
        return try await operation()
    }

    private func acquire() async throws {
        try Task.checkCancellation()
        if !busy {
            busy = true
            return
        }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if !busy {
                    busy = true
                    continuation.resume()
                } else {
                    waiters.append((waiterID, continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
    }

    private func cancelWaiter(id: UUID) {
        if let index = waiters.firstIndex(where: { $0.id == id }) {
            let entry = waiters.remove(at: index)
            entry.continuation.resume(throwing: CancellationError())
        }
    }

    private func release() {
        if let next = waiters.first {
            waiters.removeFirst()
            next.continuation.resume()
        } else {
            busy = false
        }
    }
}

/// Client for the locally hosted oMLX OpenAI-compatible server.
actor OMLXClient {
    private static let defaultTimeout: TimeInterval = 1800
    private var config: AIConfig
    private let session: URLSession
    private let localOnly: Bool

    init(config: AIConfig, localOnly: Bool = true, session: URLSession? = nil) {
        self.config = config
        self.localOnly = localOnly
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = Self.defaultTimeout
            configuration.timeoutIntervalForResource = 3600
            configuration.waitsForConnectivity = false
            self.session = URLSession(configuration: configuration)
        }
    }

    func updateConfig(_ newConfig: AIConfig) {
        config = newConfig
    }

    func currentConfig() -> AIConfig {
        config
    }

    private func validateEndpoint(_ url: URL) throws {
        guard localOnly else { return }
        let host = url.host?.lowercased() ?? ""
        let loopback = ["127.0.0.1", "localhost", "::1"]
        guard loopback.contains(host) || host.hasSuffix(".local") else {
            throw EngineFailure(
                code: "remote_blocked",
                message: "Local-only networking is enabled, so \(host) was blocked. Use a local oMLX endpoint or change the privacy setting.",
                details: nil
            )
        }
    }

    private var modelsURL: URL? {
        config.baseURL?.appendingPathComponent("models")
    }

    private var chatURL: URL? {
        config.baseURL?.appendingPathComponent("chat/completions")
    }

    private func authorizedRequest(url: URL, timeout: TimeInterval? = nil) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout ?? Self.defaultTimeout
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let key = config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    // MARK: - Discovery

    func listModels() async throws -> [AIModel] {
        guard let url = modelsURL else {
            throw EngineFailure(code: "invalid_url",
                                message: "The oMLX base URL is not valid: \(config.baseURLString)",
                                details: nil)
        }
        try validateEndpoint(url)
        let (data, response) = try await performData(for: authorizedRequest(url: url, timeout: 30))
        try Self.validate(response: response, data: data)
        do {
            let decoded = try JSONDecoder().decode(ModelList.self, from: data)
            return decoded.data.sorted { $0.id.localizedCaseInsensitiveCompare($1.id) == .orderedAscending }
        } catch {
            throw EngineFailure(code: "invalid_models_response",
                                message: "Could not read the model list from oMLX.",
                                details: String(data: data, encoding: .utf8)?.prefix(500).description)
        }
    }

    private struct ModelList: Decodable {
        let data: [AIModel]
    }

    struct HealthReport: Sendable {
        let modelCount: Int
        let models: [AIModel]
        let latency: Double
    }

    func healthCheck() async throws -> HealthReport {
        let start = Date()
        let models = try await listModels()
        return HealthReport(modelCount: models.count, models: models,
                            latency: Date().timeIntervalSince(start))
    }

    // MARK: - Chat

    func chat(messages: [ChatMessage],
              jsonSchema: [String: Any]? = nil,
              tools: [[String: Any]]? = nil,
              toolChoice: Any? = nil,
              model: String? = nil,
              disableThinking: Bool = true) async throws -> ChatResult {
        guard let url = chatURL else {
            throw EngineFailure(code: "invalid_url",
                                message: "The oMLX base URL is not valid: \(config.baseURLString)",
                                details: nil)
        }
        try validateEndpoint(url)

        let containsImages = messages.contains(where: \.hasImages)
        let rawModel = model ?? (containsImages ? config.visionModel : config.reasoningModel)
        let modelName = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !modelName.isEmpty else {
            if containsImages {
                throw EngineFailure(
                    code: "vision_unsupported",
                    message: "No vision-capable model is configured for scanned-page image input. Choose a vision model in Settings.",
                    details: nil
                )
            }
            throw EngineFailure(
                code: "no_model",
                message: "No reasoning model is selected. Choose a model from your local oMLX server in Settings.",
                details: nil
            )
        }

        let serializedMessages = messages.map { $0.toAPIDictionary() }
        let hasTools = (tools?.isEmpty == false)
        var formats: [[String: Any]?] = [nil]
        if let jsonSchema, !hasTools {
            formats = [
                ["type": "json_schema",
                 "json_schema": ["name": "modification_plan", "strict": false, "schema": jsonSchema]],
                ["type": "json_object"],
                nil
            ]
        }

        let templateModes: [Bool] = disableThinking ? [true, false] : [false]
        let requestBase = authorizedRequest(url: url)

        var preparedBodies: [(disableThinking: Bool, hasFormat: Bool, data: Data)] = []
        for disableThinkingMode in templateModes {
            for responseFormat in formats {
                var body: [String: Any] = [
                    "model": modelName,
                    "messages": serializedMessages,
                    "stream": false
                ]
                if disableThinkingMode {
                    body["chat_template_kwargs"] = ["enable_thinking": false]
                }
                if let tools, !tools.isEmpty {
                    body["tools"] = tools
                    body["tool_choice"] = toolChoice ?? "auto"
                } else if let responseFormat {
                    body["response_format"] = responseFormat
                }
                let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
                preparedBodies.append((disableThinkingMode, responseFormat != nil, data))
            }
        }

        let sessionRef = session
        let immutableBodies = preparedBodies
        let wantsJSON = jsonSchema != nil && !hasTools
        return try await InferenceGate.shared.withPermit {
            var lastError: Error?
            var skipThinkingMode = false
            for entry in immutableBodies {
                try Task.checkCancellation()
                if entry.disableThinking && skipThinkingMode { continue }

                var request = requestBase
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = entry.data

                let start = Date()
                do {
                    let (data, response) = try await Self.executeData(request, on: sessionRef)
                    try Self.validate(response: response, data: data)
                    let completion = try JSONDecoder().decode(ChatCompletion.self, from: data)
                    let choice = completion.choices.first
                    let message = choice?.message
                    let rawContent = (message?.textContent ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let strippedContent = JSONExtraction.stripReasoningTags(rawContent)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    var content = strippedContent.isEmpty ? rawContent : strippedContent

                    var parsedToolCalls = message?.normalizedToolCalls ?? []
                    if parsedToolCalls.isEmpty && hasTools {
                        let embedded = Self.extractEmbeddedToolCalls(from: strippedContent.isEmpty ? rawContent : strippedContent)
                        if !embedded.isEmpty {
                            parsedToolCalls = embedded
                            content = Self.stripEmbeddedToolCallTags(from: content)
                        }
                    }

                    if parsedToolCalls.isEmpty {
                        let needsReasoningSalvage = strippedContent.isEmpty
                            || (wantsJSON && JSONExtraction.preferredJSONObject(in: strippedContent, requirePlanKey: false) == nil)
                        if needsReasoningSalvage,
                           let reasoning = message?.anyReasoning,
                           let salvaged = JSONExtraction.preferredJSONObject(in: reasoning, requirePlanKey: false) {
                            content = salvaged
                        }
                    }

                    guard !content.isEmpty || !parsedToolCalls.isEmpty else {
                        let reasonDetail = choice?.finishReason.map { "finish_reason: \($0)" }
                        throw EngineFailure(code: "empty_completion",
                                            message: "The model returned an empty response.",
                                            details: reasonDetail)
                    }
                    return ChatResult(content: content,
                                      model: completion.model ?? modelName,
                                      usage: completion.usage,
                                      duration: Date().timeIntervalSince(start),
                                      usedStructuredOutput: entry.hasFormat,
                                      finishReason: choice?.finishReason,
                                      toolCalls: parsedToolCalls,
                                      reasoning: message?.anyReasoning)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    lastError = error
                    guard let failure = error as? EngineFailure else { throw error }
                    switch failure.code {
                    case "unsupported_parameter":
                        if entry.disableThinking {
                            skipThinkingMode = true
                            continue
                        }
                        if entry.hasFormat {
                            continue
                        }
                        throw error
                    case "empty_completion":
                        if entry.hasFormat {
                            continue
                        }
                        throw error
                    case "server_error":
                        continue
                    default:
                        throw error
                    }
                }
            }
            throw lastError ?? EngineFailure(code: "request_failed",
                                             message: "The oMLX request failed.", details: nil)
        }
    }

    /// Parses `<tool_call>{ "name": ..., "arguments": ... }</tool_call>` blocks emitted inline
    /// when a local OpenAI-compatible server returns raw Qwen-style tool call tags in `content`.
    static func extractEmbeddedToolCalls(from text: String) -> [ToolCall] {
        guard let regex = try? NSRegularExpression(
            pattern: #"<tool_call>\s*(\{[\s\S]*?\})\s*</tool_call>"#,
            options: [.caseInsensitive]
        ) else {
            return []
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        var calls: [ToolCall] = []
        for (idx, match) in regex.matches(in: text, range: range).enumerated() {
            guard let innerRange = Range(match.range(at: 1), in: text) else { continue }
            let rawJSON = String(text[innerRange])
            guard let dict = JSONExtraction.parseJSONData(rawJSON)?.object as? [String: Any],
                  let name = (dict["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty else {
                continue
            }
            let argsString: String
            if let str = dict["arguments"] as? String {
                argsString = str
            } else if let obj = dict["arguments"],
                      JSONSerialization.isValidJSONObject(obj),
                      let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
                      let encoded = String(data: data, encoding: .utf8) {
                argsString = encoded
            } else {
                argsString = "{}"
            }
            let callID = (dict["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            calls.append(ToolCall(
                id: (callID?.isEmpty == false ? callID! : "call_\(idx + 1)"),
                name: name,
                arguments: argsString
            ))
        }
        return calls
    }

    private static func stripEmbeddedToolCallTags(from text: String) -> String {
        guard let regex = try? NSRegularExpression(
            pattern: #"<tool_call>[\s\S]*?</tool_call>"#,
            options: [.caseInsensitive]
        ) else {
            return text
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Extracts the last balanced `{...}` object from free-form text (string- and escape-aware).
    static func lastJSONObject(in text: String) -> String? {
        JSONExtraction.lastJSONObject(in: text)
    }

    /// Streaming chat used for readable explanations (server-sent events), with
    /// automatic retry without `chat_template_kwargs` if rejected.
    /// Deterministic single-image OCR transcription using a specialized oMLX OCR/VLM model
    /// (e.g. PaddleOCR-VL-1.8-bf16 or GLM-OCR-bf16) at temperature 0.0.
    func recognizeImageText(dataURL: String,
                            model: String,
                            prompt: String = "OCR:") async throws -> String {
        guard let url = chatURL else {
            throw EngineFailure(code: "invalid_url", message: "The oMLX base URL is invalid.", details: nil)
        }
        try validateEndpoint(url)
        let body: [String: Any] = [
            "model": model,
            "messages": [
                [
                    "role": "user",
                    "content": [
                        ["type": "text", "text": prompt],
                        ["type": "image_url", "image_url": ["url": dataURL]]
                    ]
                ]
            ],
            "temperature": 0.0,
            "max_tokens": 256,
            "stream": false
        ]
        let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        var request = authorizedRequest(url: url, timeout: 60)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        let sessionRef = session
        return try await InferenceGate.shared.withPermit {
            let (respData, response) = try await Self.executeData(request, on: sessionRef)
            try Self.validate(response: response, data: respData)
            let completion = try JSONDecoder().decode(ChatCompletion.self, from: respData)
            let raw = completion.choices.first?.message.textContent ?? ""
            return JSONExtraction.stripReasoningTags(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    func streamChat(messages: [ChatMessage],
                    model: String? = nil,
                    onDelta: @escaping @Sendable (String) -> Void) async throws -> ChatResult {
        guard let url = chatURL else {
            throw EngineFailure(code: "invalid_url",
                                message: "The oMLX base URL is not valid.", details: nil)
        }
        try validateEndpoint(url)
        let modelName = (model ?? config.reasoningModel).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !modelName.isEmpty else {
            throw EngineFailure(code: "no_model",
                                message: "No reasoning model is selected. Choose a model in Settings.",
                                details: nil)
        }

        let serializedMessages = messages.map { $0.toAPIDictionary() }
        let requestBase = authorizedRequest(url: url)

        var bodies: [(disableThinking: Bool, data: Data)] = []
        for disableThinking in [true, false] {
            var body: [String: Any] = [
                "model": modelName,
                "messages": serializedMessages,
                "stream": true
            ]
            if disableThinking {
                body["chat_template_kwargs"] = ["enable_thinking": false]
            }
            bodies.append((disableThinking, try JSONSerialization.data(withJSONObject: body)))
        }

        let sessionRef = session
        let immutableBodies = bodies
        return try await InferenceGate.shared.withPermit {
            for attempt in immutableBodies {
                try Task.checkCancellation()
                var request = requestBase
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = attempt.data

                let start = Date()
                let bytes: URLSession.AsyncBytes
                let response: URLResponse
                do {
                    (bytes, response) = try await sessionRef.bytes(for: request)
                } catch {
                    throw Self.mapNetworkError(error)
                }

                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    var errorBytes = Data()
                    for try await byte in bytes {
                        errorBytes.append(byte)
                        if errorBytes.count >= 1024 { break }
                    }
                    do {
                        try Self.validate(response: response, data: errorBytes)
                    } catch let failure as EngineFailure
                        where failure.code == "unsupported_parameter" && attempt.disableThinking {
                        continue
                    }
                }

                var content = ""
                var reasoning = ""
                for try await line in bytes.lines {
                    try Task.checkCancellation()
                    guard line.hasPrefix("data:") else { continue }
                    let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                    if payload == "[DONE]" { break }
                    guard let data = payload.data(using: .utf8),
                          let chunk = try? JSONDecoder().decode(StreamChunk.self, from: data) else { continue }
                    if let delta = chunk.choices.first?.delta.anyReasoning, !delta.isEmpty {
                        reasoning += delta
                    }
                    if let delta = chunk.choices.first?.delta.content, !delta.isEmpty {
                        content += delta
                        onDelta(delta)
                    }
                }
                if content.isEmpty, let salvaged = Self.lastJSONObject(in: reasoning) {
                    content = salvaged
                }
                if content.isEmpty, !reasoning.isEmpty {
                    content = reasoning
                    onDelta(reasoning)
                }
                return ChatResult(content: content,
                                  model: modelName,
                                  usage: nil,
                                  duration: Date().timeIntervalSince(start),
                                  usedStructuredOutput: false)
            }
            throw EngineFailure(code: "request_failed",
                                message: "The streaming oMLX request failed.",
                                details: nil)
        }
    }

    private func performData(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await Self.executeData(request, on: session)
    }

    private static func executeData(_ request: URLRequest, on session: URLSession) async throws -> (Data, URLResponse) {
        do {
            return try await session.data(for: request)
        } catch {
            throw mapNetworkError(error)
        }
    }

    private static func mapNetworkError(_ error: Error) -> Error {
        if error is CancellationError { return error }
        guard let urlError = error as? URLError else { return error }
        switch urlError.code {
        case .cancelled:
            return CancellationError()
        case .timedOut:
            return EngineFailure(
                code: "timeout",
                message: "The local oMLX server timed out before completing the response.",
                details: urlError.localizedDescription
            )
        case .cannotConnectToHost, .cannotFindHost, .notConnectedToInternet, .networkConnectionLost:
            return EngineFailure(
                code: "server_offline",
                message: "Could not reach the local oMLX server. Make sure it is running and check the base URL in Settings.",
                details: urlError.localizedDescription
            )
        default:
            return EngineFailure(
                code: "network_error",
                message: "Network error communicating with oMLX: \(urlError.localizedDescription)",
                details: nil
            )
        }
    }

    private struct StreamChunk: Decodable {
        struct Choice: Decodable {
            struct Delta: Decodable {
                let content: String?
                let reasoningContent: String?
                let reasoning: String?

                var anyReasoning: String? { reasoningContent ?? reasoning }

                enum CodingKeys: String, CodingKey {
                    case content
                    case reasoningContent = "reasoning_content"
                    case reasoning
                }
            }
            let delta: Delta
        }
        let choices: [Choice]
    }

    private struct ChatCompletion: Decodable {
        struct Choice: Decodable {
            struct ContentPart: Decodable {
                let type: String?
                let text: String?
            }

            struct RawToolCall: Decodable {
                struct FunctionBody: Decodable {
                    let name: String
                    let arguments: String

                    enum CodingKeys: String, CodingKey {
                        case name, arguments
                    }

                    init(from decoder: Decoder) throws {
                        let container = try decoder.container(keyedBy: CodingKeys.self)
                        name = try container.decode(String.self, forKey: .name)
                        if let str = try? container.decode(String.self, forKey: .arguments) {
                            arguments = str
                        } else if let value = try? container.decode(JSONValue.self, forKey: .arguments),
                                  let data = try? JSONEncoder().encode(value),
                                  let encoded = String(data: data, encoding: .utf8) {
                            arguments = encoded
                        } else {
                            arguments = "{}"
                        }
                    }
                }

                let id: String?
                let function: FunctionBody
            }

            struct Message: Decodable {
                let content: String?
                let reasoningContent: String?
                let reasoning: String?
                let toolCalls: [RawToolCall]?

                var anyReasoning: String? { reasoningContent ?? reasoning }
                var textContent: String { content ?? "" }

                var normalizedToolCalls: [ToolCall] {
                    (toolCalls ?? []).enumerated().compactMap { index, raw in
                        let name = raw.function.name.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !name.isEmpty else { return nil }
                        let callID = raw.id?.trimmingCharacters(in: .whitespacesAndNewlines)
                        return ToolCall(
                            id: (callID?.isEmpty == false ? callID! : "call_\(index + 1)"),
                            name: name,
                            arguments: raw.function.arguments
                        )
                    }
                }

                enum CodingKeys: String, CodingKey {
                    case content
                    case reasoningContent = "reasoning_content"
                    case reasoning
                    case toolCalls = "tool_calls"
                }

                init(from decoder: Decoder) throws {
                    let container = try decoder.container(keyedBy: CodingKeys.self)
                    var partReasoning: String?
                    if let text = try? container.decode(String.self, forKey: .content) {
                        content = text
                    } else if let parts = try? container.decode([ContentPart].self, forKey: .content) {
                        var visible: [String] = []
                        var hidden: [String] = []
                        for part in parts {
                            guard let text = part.text, !text.isEmpty else { continue }
                            if let type = part.type?.lowercased(),
                               type.contains("reason") || type.contains("think") {
                                hidden.append(text)
                            } else {
                                visible.append(text)
                            }
                        }
                        content = visible.isEmpty ? nil : visible.joined()
                        partReasoning = hidden.isEmpty ? nil : hidden.joined()
                    } else {
                        content = nil
                    }
                    reasoningContent = try? container.decode(String.self, forKey: .reasoningContent)
                    reasoning = (try? container.decode(String.self, forKey: .reasoning)) ?? partReasoning
                    toolCalls = try? container.decode([RawToolCall].self, forKey: .toolCalls)
                }
            }
            let message: Message
            let finishReason: String?

            enum CodingKeys: String, CodingKey {
                case message
                case finishReason = "finish_reason"
            }
        }
        let model: String?
        let choices: [Choice]
        let usage: ChatUsage?
    }

    private static func validate(response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard (200..<300).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            let detail = body.prefix(700).description
            let lowered = body.lowercased()
            if http.statusCode == 404 {
                if lowered.contains("model") {
                    throw EngineFailure(
                        code: "model_not_found",
                        message: "oMLX could not find the selected model (HTTP 404). Refresh models in Settings.",
                        details: detail
                    )
                }
                throw EngineFailure(
                    code: "endpoint_not_found",
                    message: "oMLX returned HTTP 404 for the endpoint. Verify the base URL ends with /v1.",
                    details: detail
                )
            }
            if http.statusCode == 400 || http.statusCode == 422 {
                if lowered.contains("tool_choice") || lowered.contains("tool call")
                    || lowered.contains("tool-call") || lowered.contains("tools")
                    || lowered.contains("function call") {
                    throw EngineFailure(
                        code: "tools_unsupported",
                        message: "This oMLX endpoint rejected tool calling (HTTP \(http.statusCode)).",
                        details: detail
                    )
                }
                if lowered.contains("response_format") || lowered.contains("json_schema")
                    || lowered.contains("structured") {
                    throw EngineFailure(
                        code: "server_error",
                        message: "oMLX rejected the structured output format (HTTP \(http.statusCode)).",
                        details: detail
                    )
                }
                if lowered.contains("chat_template_kwargs") || lowered.contains("enable_thinking")
                    || lowered.contains("extra fields") || lowered.contains("unknown field") {
                    throw EngineFailure(
                        code: "unsupported_parameter",
                        message: "This oMLX build rejected the thinking-control parameter.",
                        details: detail
                    )
                }
                if lowered.contains("prefill_memory_exceeded") || lowered.contains("prefill memory") {
                    throw EngineFailure(
                        code: "prefill_memory_exceeded",
                        message: "oMLX prefill memory guard rejected the prompt size.",
                        details: detail
                    )
                }
                if lowered.contains("image") && (lowered.contains("support") || lowered.contains("multimodal") || lowered.contains("vision")) {
                    throw EngineFailure(
                        code: "vision_unsupported",
                        message: "The selected model does not accept image inputs. Choose a vision-capable model in Settings.",
                        details: detail
                    )
                }
                throw EngineFailure(
                    code: "server_error",
                    message: "oMLX rejected the request (HTTP \(http.statusCode)).",
                    details: detail
                )
            }
            throw EngineFailure(
                code: "server_error",
                message: "oMLX returned HTTP \(http.statusCode).",
                details: detail
            )
        }
    }
}
