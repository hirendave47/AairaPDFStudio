import Foundation

/// Client for the locally hosted oMLX OpenAI-compatible server.
actor OMLXClient {
    private var config: AIConfig
    private let session: URLSession
    private let localOnly: Bool

    init(config: AIConfig, localOnly: Bool = true) {
        self.config = config
        self.localOnly = localOnly
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = config.timeout
        configuration.timeoutIntervalForResource = config.timeout
        configuration.waitsForConnectivity = false
        session = URLSession(configuration: configuration)
    }

    func updateConfig(_ newConfig: AIConfig) {
        config = newConfig
    }

    private func validateEndpoint(_ url: URL) throws {
        guard localOnly else { return }
        let host = url.host?.lowercased() ?? ""
        let loopback = ["127.0.0.1", "localhost", "::1"]
        guard loopback.contains(host) || host.hasSuffix(".local") else {
            throw EngineFailure(code: "remote_blocked",
                                message: "Local-only networking is enabled, so \(host) was blocked. Use a local oMLX endpoint or change the privacy setting.",
                                details: nil)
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
        request.timeoutInterval = timeout ?? config.timeout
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
        let (data, response) = try await session.data(for: authorizedRequest(url: url, timeout: 30))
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
              temperature: Double? = nil,
              maxTokens: Int? = nil,
              model: String? = nil,
              disableThinking: Bool = true) async throws -> ChatResult {
        guard let url = chatURL else {
            throw EngineFailure(code: "invalid_url",
                                message: "The oMLX base URL is not valid: \(config.baseURLString)",
                                details: nil)
        }
        try validateEndpoint(url)
        let modelName = model ?? config.reasoningModel
        guard !modelName.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw EngineFailure(code: "no_model",
                                message: "No reasoning model is selected. Choose a model in Settings.",
                                details: nil)
        }

        var formats: [[String: Any]?] = [nil]
        if let jsonSchema, config.useStructuredOutput {
            formats = [
                ["type": "json_schema",
                 "json_schema": ["name": "modification_plan", "strict": false, "schema": jsonSchema]],
                ["type": "json_object"],
                nil
            ]
        }

        // Reasoning-style models (Qwen 3/4, DeepSeek, ...) can spend the whole
        // token budget on `reasoning_content` and leave `content` empty. Ask the
        // chat template to skip thinking, but fall back cleanly if this server
        // build does not understand the extra parameter.
        let templateModes: [Bool] = disableThinking ? [true, false] : [false]
        var lastError: Error?

        templateLoop: for disableThinkingMode in templateModes {
            for responseFormat in formats {
                var body: [String: Any] = [
                    "model": modelName,
                    "messages": messages.map { ["role": $0.role, "content": $0.content] },
                    "temperature": temperature ?? config.temperature,
                    "max_tokens": maxTokens ?? config.maxTokens,
                    "stream": false
                ]
                if disableThinkingMode {
                    body["chat_template_kwargs"] = ["enable_thinking": false]
                }
                if let responseFormat { body["response_format"] = responseFormat }

                var request = authorizedRequest(url: url)
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONSerialization.data(withJSONObject: body)

                let start = Date()
                do {
                    let (data, response) = try await session.data(for: request)
                    try Self.validate(response: response, data: data)
                    let completion = try JSONDecoder().decode(ChatCompletion.self, from: data)
                    let message = completion.choices.first?.message
                    var content = (message?.content ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if content.isEmpty,
                       let reasoning = message?.reasoningContent,
                       let salvaged = Self.lastJSONObject(in: reasoning) {
                        // Thinking-only reply: recover the final JSON object.
                        content = salvaged
                    }
                    guard !content.isEmpty else {
                        throw EngineFailure(code: "empty_completion",
                                            message: "The model returned an empty response.",
                                            details: nil)
                    }
                    return ChatResult(content: content,
                                      model: completion.model ?? modelName,
                                      usage: completion.usage,
                                      duration: Date().timeIntervalSince(start),
                                      usedStructuredOutput: responseFormat != nil)
                } catch {
                    lastError = error
                    guard let failure = error as? EngineFailure else { throw error }
                    switch failure.code {
                    case "unsupported_parameter":
                        // The server rejected `chat_template_kwargs`; retry the
                        // whole format matrix without it.
                        if disableThinkingMode { continue templateLoop }
                        throw error
                    case "server_error":
                        continue // retry with a simpler response format
                    default:
                        throw error
                    }
                }
            }
        }
        throw lastError ?? EngineFailure(code: "request_failed",
                                         message: "The oMLX request failed.", details: nil)
    }

    /// Extracts the last balanced `{...}` object from free-form text. Used as a
    /// last-resort fallback when a reasoning model leaves `content` empty.
    static func lastJSONObject(in text: String) -> String? {
        let chars = Array(text)
        var end = chars.count - 1
        while end >= 0 {
            if chars[end] == "}" {
                var depth = 0
                var start = end
                while start >= 0 {
                    if chars[start] == "}" {
                        depth += 1
                    } else if chars[start] == "{" {
                        depth -= 1
                        if depth == 0 { break }
                    }
                    start -= 1
                }
                if depth == 0, start >= 0 {
                    let candidate = String(chars[start...end])
                    if candidate.contains(":") { return candidate }
                }
            }
            end -= 1
        }
        return nil
    }

    /// Streaming chat used for readable explanations (server-sent events).
    func streamChat(messages: [ChatMessage],
                    model: String? = nil,
                    onDelta: @escaping @Sendable (String) -> Void) async throws -> ChatResult {
        guard let url = chatURL else {
            throw EngineFailure(code: "invalid_url",
                                message: "The oMLX base URL is not valid.", details: nil)
        }
        try validateEndpoint(url)
        var request = authorizedRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "model": model ?? config.reasoningModel,
            "messages": messages.map { ["role": $0.role, "content": $0.content] },
            "temperature": config.temperature,
            "max_tokens": config.maxTokens,
            "stream": true,
            "chat_template_kwargs": ["enable_thinking": false]
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let start = Date()
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw EngineFailure(code: "server_error",
                                message: "oMLX returned HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0).",
                                details: nil)
        }

        var content = ""
        var reasoning = ""
        for try await line in bytes.lines {
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            guard let data = payload.data(using: .utf8),
                  let chunk = try? JSONDecoder().decode(StreamChunk.self, from: data) else { continue }
            if let delta = chunk.choices.first?.delta.reasoningContent, !delta.isEmpty {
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
        return ChatResult(content: content, model: model ?? config.reasoningModel,
                          usage: nil, duration: Date().timeIntervalSince(start),
                          usedStructuredOutput: false)
    }

    private struct StreamChunk: Decodable {
        struct Choice: Decodable {
            struct Delta: Decodable {
                let content: String?
                let reasoningContent: String?

                enum CodingKeys: String, CodingKey {
                    case content
                    case reasoningContent = "reasoning_content"
                }
            }
            let delta: Delta
        }
        let choices: [Choice]
    }

    private struct ChatCompletion: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable {
                let content: String?
                let reasoningContent: String?

                enum CodingKeys: String, CodingKey {
                    case content
                    case reasoningContent = "reasoning_content"
                }
            }
            let message: Message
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
            if http.statusCode == 404 {
                throw EngineFailure(code: "model_not_found",
                                    message: "oMLX could not find the requested model or endpoint (HTTP 404).",
                                    details: detail)
            }
            let lowered = body.lowercased()
            if http.statusCode == 400 || http.statusCode == 422 {
                if lowered.contains("chat_template_kwargs") || lowered.contains("enable_thinking")
                    || lowered.contains("extra fields") || lowered.contains("unknown field") {
                    throw EngineFailure(code: "unsupported_parameter",
                                        message: "This oMLX build rejected the thinking-control parameter.",
                                        details: detail)
                }
                throw EngineFailure(code: "server_error",
                                    message: "oMLX rejected the request (HTTP \(http.statusCode)).",
                                    details: detail)
            }
            throw EngineFailure(code: "server_error",
                                message: "oMLX returned HTTP \(http.statusCode).",
                                details: detail)
        }
    }
}
