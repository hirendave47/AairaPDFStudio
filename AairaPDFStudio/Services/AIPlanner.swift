import Foundation
import PDFKit

struct PlanOutcome: Sendable {
    let plan: ModificationPlan
    let rawResponse: String
    let model: String
    let duration: Double
    let usage: ChatUsage?
    let issues: [PlanIssue]
    let attempts: Int
    let usedVisionModel: Bool
}

/// Orchestrates: prompt → oMLX → JSON extraction → decoding → validation.
actor AIPlanner {
    private let client: OMLXClient

    init(client: OMLXClient) {
        self.client = client
    }

    func generatePlan(instruction: String,
                      document: PDFDocumentInfo,
                      ocr: [Int: OCRPageResult],
                      ocrAvailable: Bool,
                      sourceURL: URL? = nil,
                      maxImageMegapixels: Int = 100) async throws -> PlanOutcome {
        let config = await client.currentConfig()
        let system = ChatMessage.system(PromptLibrary.systemPrompt())
        let schema = OperationCatalog.planJSONSchema()

        // Optional local vision fallback for up to 2 scanned pages with low/missing OCR.
        let visionModel = config.visionModel.trimmingCharacters(in: .whitespacesAndNewlines)
        var attachedPages: [Int] = []
        var imageURLs: [String] = []
        if !visionModel.isEmpty, let sourceURL {
            let candidates = document.pages
                .filter { page in
                    page.classification == "scanned" && (ocr[page.number]?.averageConfidence ?? 0) < 0.55
                }
                .prefix(2)
            if !candidates.isEmpty, let pdf = PDFDocument(url: sourceURL) {
                for pageInfo in candidates {
                    if let pdfPage = pdf.page(at: pageInfo.number - 1),
                       let dataURL = OCRService.renderJPEGDataURL(
                           page: pdfPage,
                           dpi: 120,
                           quality: 0.78,
                           maxMegapixels: min(25, max(1, maxImageMegapixels))
                       ) {
                        attachedPages.append(pageInfo.number)
                        imageURLs.append(dataURL)
                    }
                }
            }
        }

        let userText = PromptLibrary.planUserPrompt(
            instruction: instruction,
            document: document,
            ocr: ocr,
            contextLength: config.contextLength,
            maxTokens: config.maxTokens,
            attachedVisionPages: attachedPages
        )
        var usedVision = !imageURLs.isEmpty
        var activeModel: String? = usedVision ? visionModel : nil
        var user = ChatMessage.user(userText, images: imageURLs)

        let first: ChatResult
        do {
            first = try await client.chat(
                messages: [system, user],
                jsonSchema: schema,
                temperature: config.temperature,
                maxTokens: config.maxTokens,
                model: activeModel
            )
        } catch let failure as EngineFailure where usedVision && (failure.code == "vision_unsupported" || failure.code == "model_not_found") {
            AppLogger.log(.warning, category: "Planner", message: "Vision model fallback triggered: \(failure.message)")
            usedVision = false
            activeModel = nil
            user = ChatMessage.user(PromptLibrary.planUserPrompt(
                instruction: instruction,
                document: document,
                ocr: ocr,
                contextLength: config.contextLength,
                maxTokens: config.maxTokens
            ))
            first = try await client.chat(
                messages: [system, user],
                jsonSchema: schema,
                temperature: config.temperature,
                maxTokens: config.maxTokens
            )
        }

        var currentResult = first
        var attempts = 1
        var raw = first.content
        var duration = first.duration
        var plan: ModificationPlan

        do {
            plan = try decodePlan(from: currentResult.content, finishReason: currentResult.finishReason)
        } catch let firstFailure as EngineFailure {
            AppLogger.log(
                .warning,
                category: "Planner",
                message: "Initial plan decode failed; retrying with plain JSON output",
                containsDocumentText: false
            )
            let hasParseableJSON = !JSONExtraction
                .candidateStrings(from: currentResult.content, includeReasoningFallback: false)
                .compactMap(JSONExtraction.parseJSONData)
                .isEmpty
            let retryMessages: [ChatMessage]
            if (currentResult.usedStructuredOutput && !hasParseableJSON) || currentResult.finishReason == "length" {
                retryMessages = [system, user]
            } else {
                let repairPrompt = PromptLibrary.decodeRetryPrompt(
                    original: instruction,
                    previousResponse: currentResult.content,
                    reason: firstFailure.details ?? firstFailure.message
                )
                retryMessages = [system, user, .assistant(String(currentResult.content.prefix(2000))), .user(repairPrompt)]
            }

            let retryResult: ChatResult
            do {
                retryResult = try await client.chat(
                    messages: retryMessages,
                    jsonSchema: nil,
                    temperature: min(config.temperature, 0.1),
                    maxTokens: config.maxTokens,
                    model: activeModel
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let retryFailure as EngineFailure where retryFailure.code == "empty_completion" {
                throw firstFailure
            }
            attempts += 1
            duration += retryResult.duration
            raw = retryResult.content
            currentResult = retryResult

            do {
                plan = try decodePlan(from: retryResult.content, finishReason: retryResult.finishReason)
            } catch let secondFailure as EngineFailure {
                let hasTextModel = !config.reasoningModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                guard usedVision, hasTextModel, (document.hasTextLayer || !ocr.isEmpty) else {
                    throw secondFailure
                }
                AppLogger.log(
                    .warning,
                    category: "Planner",
                    message: "Vision plan decode failed twice; retrying with text model",
                    containsDocumentText: false
                )
                usedVision = false
                activeModel = nil
                user = ChatMessage.user(PromptLibrary.planUserPrompt(
                    instruction: instruction,
                    document: document,
                    ocr: ocr,
                    contextLength: config.contextLength,
                    maxTokens: config.maxTokens
                ))
                let textRetry: ChatResult
                do {
                    textRetry = try await client.chat(
                        messages: [system, user],
                        jsonSchema: nil,
                        temperature: min(config.temperature, 0.1),
                        maxTokens: config.maxTokens,
                        model: nil
                    )
                } catch is CancellationError {
                    throw CancellationError()
                } catch let textFailure as EngineFailure where textFailure.code == "empty_completion" {
                    throw secondFailure
                }
                attempts += 1
                duration += textRetry.duration
                raw = textRetry.content
                currentResult = textRetry
                plan = try decodePlan(from: textRetry.content, finishReason: textRetry.finishReason)
            }
        }

        var issues = ModificationPlanValidator.validate(plan,
                                                        document: document,
                                                        ocrAvailable: ocrAvailable,
                                                        ocr: ocr)

        let blocking = issues.filter { $0.severity == .error }
        if !blocking.isEmpty {
            let retryMessage = PromptLibrary.retryPrompt(
                original: instruction,
                previousResponse: currentResult.content,
                issues: blocking
            )
            let hasSchemaMismatch = blocking.contains {
                $0.message.contains("unsupported parameter") || $0.message.contains("missing required parameter")
            }
            let second = try await client.chat(
                messages: [system, user, .assistant(currentResult.content), .user(retryMessage)],
                jsonSchema: (currentResult.usedStructuredOutput && hasSchemaMismatch) ? nil : schema,
                temperature: min(config.temperature, 0.1),
                maxTokens: config.maxTokens,
                model: activeModel
            )
            attempts += 1
            duration += second.duration
            raw = second.content
            if let repaired = try? decodePlan(from: second.content, finishReason: second.finishReason) {
                let repairedIssues = ModificationPlanValidator.validate(repaired,
                                                                        document: document,
                                                                        ocrAvailable: ocrAvailable,
                                                                        ocr: ocr)
                if repairedIssues.filter({ $0.severity == .error }).count <= blocking.count {
                    plan = repaired
                    issues = repairedIssues
                    currentResult = second
                }
            }
        }

        // Fill a missing remove_text target only when the user wrote a quoted string.
        var repaired = false
        if let quoted = Self.firstQuotedSegment(in: instruction) {
            for index in plan.operations.indices where plan.operations[index].type == "remove_text" {
                let target = plan.operations[index].targetText?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if target.count < 2 {
                    plan.operations[index].targetText = quoted
                    repaired = true
                }
            }
        }
        if repaired {
            issues = ModificationPlanValidator.validate(plan,
                                                        document: document,
                                                        ocrAvailable: ocrAvailable,
                                                        ocr: ocr)
            issues.append(PlanIssue(
                severity: .warning,
                message: "The model omitted the target text, so the quoted text from your instruction was used. Please confirm it is correct.",
                operationID: plan.operations.first?.id
            ))
        }

        return PlanOutcome(
            plan: plan,
            rawResponse: raw,
            model: currentResult.model,
            duration: duration,
            usage: currentResult.usage,
            issues: issues,
            attempts: attempts,
            usedVisionModel: usedVision
        )
    }

    func analyzeDocument(document: PDFDocumentInfo,
                         ocr: [Int: OCRPageResult],
                         streaming: Bool,
                         onDelta: @escaping @Sendable (String) -> Void) async throws -> ChatResult {
        let config = await client.currentConfig()
        let messages: [ChatMessage] = [
            .system(PromptLibrary.analyzeSystemPrompt()),
            .user(PromptLibrary.analyzeUserPrompt(
                document: document,
                ocr: ocr,
                contextLength: config.contextLength,
                maxTokens: config.maxTokens
            ))
        ]
        if streaming {
            return try await client.streamChat(messages: messages, maxTokens: config.maxTokens, onDelta: onDelta)
        }
        let result = try await client.chat(messages: messages, temperature: config.temperature, maxTokens: config.maxTokens)
        onDelta(result.content)
        return result
    }

    /// Returns the first quoted segment (`"…"`, `“…”`, `'…'`) in an instruction.
    nonisolated static func firstQuotedSegment(in text: String) -> String? {
        let pairs: [(Character, Character)] = [("\"", "\""), ("“", "”"), ("‘", "’"), ("'", "'")]
        for (open, close) in pairs {
            guard let start = text.firstIndex(of: open) else { continue }
            let after = text.index(after: start)
            guard let end = text[after...].firstIndex(of: close), end > after else { continue }
            let candidate = String(text[after..<end])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if candidate.count >= 3 && candidate.count <= 300 { return candidate }
        }
        return nil
    }

    func explain(plan: ModificationPlan,
                 instruction: String,
                 streaming: Bool = true,
                 onDelta: @escaping @Sendable (String) -> Void) async throws -> ChatResult {
        let config = await client.currentConfig()
        let summary = plan.operations.map { operation in
            "\(operation.type): \(operation.targetSummary)"
        }.joined(separator: "\n")
        let message = ChatMessage.user("""
        Instruction: \(instruction)
        Plan summary: \(plan.summary)
        Operations:
        \(summary)
        Review required: \(plan.requiresReview)
        """)
        let messages: [ChatMessage] = [.system(PromptLibrary.explainSystemPrompt()), message]
        if streaming {
            return try await client.streamChat(messages: messages, maxTokens: config.maxTokens, onDelta: onDelta)
        }
        let result = try await client.chat(messages: messages, temperature: config.temperature, maxTokens: config.maxTokens)
        onDelta(result.content)
        return result
    }

    // MARK: - JSON extraction

    nonisolated func decodePlan(from content: String, finishReason: String? = nil) throws -> ModificationPlan {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase

        let primaryCandidates = JSONExtraction.candidateStrings(from: content, includeReasoningFallback: false)
        var firstError: String?
        var sawObjectWithoutOperations = false

        func tryDecode(candidates: [String], strictPlanKey: Bool) -> ModificationPlan? {
            for candidate in candidates {
                guard let parsed = JSONExtraction.parseJSONData(candidate) else { continue }
                guard let planData = Self.unwrapPlanData(from: parsed.object,
                                                         rawData: parsed.data,
                                                         strictPlanKey: strictPlanKey,
                                                         isTopLevel: true) else {
                    if !strictPlanKey, parsed.object is [String: Any] {
                        sawObjectWithoutOperations = true
                    }
                    continue
                }
                do {
                    let plan = try decoder.decode(ModificationPlan.self, from: planData)
                    return Self.normalize(plan)
                } catch {
                    if firstError == nil {
                        firstError = Self.describeDecodingError(error)
                    }
                }
            }
            return nil
        }

        if let plan = tryDecode(candidates: primaryCandidates, strictPlanKey: false) {
            return plan
        }

        let primarySet = Set(primaryCandidates)
        let reasoningCandidates = JSONExtraction
            .candidateStrings(from: content, includeReasoningFallback: true)
            .filter { !primarySet.contains($0) }
        if let plan = tryDecode(candidates: reasoningCandidates, strictPlanKey: true) {
            return plan
        }

        let cleaned = Self.extractJSONObject(from: content)
        let baseReason: String
        if let firstError {
            baseReason = firstError
        } else if sawObjectWithoutOperations {
            baseReason = "JSON object is missing the required 'operations' array."
        } else if content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            baseReason = "The model returned an empty response."
        } else {
            baseReason = "No complete JSON object was found in the model output."
        }

        let truncationPrefix = finishReason == "length"
            ? "Response was truncated at the max_tokens limit (increase Max Tokens in Settings → AI). "
            : ""
        let snippet = String(cleaned.prefix(700))
        let fullDetails = snippet.isEmpty
            ? "\(truncationPrefix)\(baseReason)"
            : "\(truncationPrefix)\(baseReason)\n\nResponse excerpt: \(snippet)"
        let sanitizedDetails = AppLogger.sanitize(fullDetails, allowDocumentText: AppLogger.storeDocumentText)

        AppLogger.log(
            .warning,
            category: "Planner",
            message: "Invalid plan JSON (\(truncationPrefix)\(baseReason)): \(cleaned.prefix(800))",
            containsDocumentText: true
        )
        throw EngineFailure(
            code: "invalid_plan",
            message: "The model did not return a valid modification plan.",
            details: sanitizedDetails
        )
    }

    nonisolated private static let wrapperKeys = [
        "plan", "modification_plan", "modificationPlan", "result", "response"
    ]

    nonisolated private static func unwrapPlanData(from object: Any,
                                                   rawData: Data,
                                                   strictPlanKey: Bool,
                                                   isTopLevel: Bool,
                                                   depth: Int = 0) -> Data? {
        guard depth < 4 else { return nil }
        if let dict = object as? [String: Any] {
            if dict["operations"] is [Any] {
                return isTopLevel ? rawData : (try? JSONSerialization.data(withJSONObject: dict))
            }
            if let singleOp = dict["operations"] as? [String: Any] {
                var wrapped = dict
                wrapped["operations"] = [singleOp]
                return try? JSONSerialization.data(withJSONObject: wrapped)
            }
            for key in wrapperKeys {
                guard let nested = dict[key] else { continue }
                if let nestedString = nested as? String,
                   let parsedNested = JSONExtraction.parseJSONData(nestedString),
                   let unwrapped = unwrapPlanData(from: parsedNested.object,
                                                  rawData: parsedNested.data,
                                                  strictPlanKey: strictPlanKey,
                                                  isTopLevel: true,
                                                  depth: depth + 1) {
                    return unwrapped
                }
                if let unwrapped = unwrapPlanData(from: nested,
                                                  rawData: rawData,
                                                  strictPlanKey: strictPlanKey,
                                                  isTopLevel: false,
                                                  depth: depth + 1) {
                    return unwrapped
                }
            }
            if !strictPlanKey,
               let opType = dict["type"] as? String,
               !opType.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let summary = (dict["rationale"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let envelope: [String: Any] = [
                    "summary": (summary?.isEmpty == false ? summary! : "Proposed changes"),
                    "operations": [dict]
                ]
                return try? JSONSerialization.data(withJSONObject: envelope)
            }
            return nil
        }
        if !strictPlanKey,
           let opDicts = object as? [[String: Any]],
           !opDicts.isEmpty,
           opDicts.allSatisfy({ ($0["type"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false }) {
            let envelope: [String: Any] = [
                "summary": "Proposed changes",
                "operations": opDicts
            ]
            return try? JSONSerialization.data(withJSONObject: envelope)
        }
        return nil
    }

    nonisolated private static func formatCodingPath(_ path: [CodingKey]) -> String {
        guard !path.isEmpty else { return "root" }
        var formatted = ""
        for key in path {
            if let index = key.intValue {
                formatted += "[\(index)]"
            } else {
                formatted += formatted.isEmpty ? key.stringValue : ".\(key.stringValue)"
            }
        }
        return formatted
    }

    nonisolated private static func describeDecodingError(_ error: Error) -> String {
        guard let decodingError = error as? DecodingError else {
            return error.localizedDescription
        }
        switch decodingError {
        case .keyNotFound(let key, let context):
            let path = formatCodingPath(context.codingPath + [key])
            return "Missing required field '\(path)'."
        case .typeMismatch(let expected, let context):
            let path = formatCodingPath(context.codingPath)
            return "Invalid type at '\(path)' (expected \(expected)): \(context.debugDescription)"
        case .valueNotFound(let expected, let context):
            let path = formatCodingPath(context.codingPath)
            return "Missing value at '\(path)' (expected \(expected))."
        case .dataCorrupted(let context):
            let path = formatCodingPath(context.codingPath)
            return "Invalid value at '\(path)': \(context.debugDescription)"
        @unknown default:
            return decodingError.localizedDescription
        }
    }

    /// Repairs harmless parameter aliases and descriptive cross-operation metadata local models
    /// emit from the flat JSON schema before strict validation runs. Unknown keys and filesystem
    /// path parameters (`output`, `files`) are intentionally never stripped.
    nonisolated static func normalize(_ plan: ModificationPlan) -> ModificationPlan {
        var plan = plan
        plan.operations = plan.operations.map { operation in
            var operation = operation
            switch operation.type {
            case "remove_text":
                if (operation.targetText ?? "").isEmpty,
                   let text = operation.text,
                   !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    operation.targetText = text
                    operation.text = nil
                }
                if operation.pages == nil && operation.page == nil {
                    operation.pages = .string("all")
                }
            case "add_text":
                if (operation.text ?? "").isEmpty,
                   let replacement = operation.replacementText,
                   !replacement.isEmpty {
                    operation.text = replacement
                    operation.replacementText = nil
                }
            default:
                break
            }

            if let allowed = OperationCatalog.allowedFields(for: operation.type) {
                var extraNotes: [String] = []
                func foldIfDisallowed(_ key: String, _ keyPath: WritableKeyPath<PlanOperation, String?>) {
                    guard !allowed.contains(key), let raw = operation[keyPath: keyPath] else { return }
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { extraNotes.append(trimmed) }
                    operation[keyPath: keyPath] = nil
                }
                foldIfDisallowed("title", \.title)
                foldIfDisallowed("subtitle", \.subtitle)
                foldIfDisallowed("notes", \.notes)
                foldIfDisallowed("note", \.note)
                if !extraNotes.isEmpty {
                    let existing = operation.rationale?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    operation.rationale = ([existing].filter { !$0.isEmpty } + extraNotes).joined(separator: " — ")
                }

                // Drop whitespace-only placeholder strings emitted for unrelated optional keys.
                let optionalStrings: [(String, WritableKeyPath<PlanOperation, String?>)] = [
                    ("target_text", \.targetText), ("replacement_text", \.replacementText),
                    ("match", \.match), ("fill", \.fill), ("text", \.text),
                    ("text_color", \.textColor), ("position", \.position), ("font", \.font),
                    ("color", \.color), ("header", \.header), ("footer", \.footer),
                    ("format", \.format), ("author", \.author), ("subject", \.subject),
                    ("keywords", \.keywords), ("level", \.level), ("language", \.language),
                    ("annotation", \.annotation), ("currency", \.currency), ("system", \.system),
                    ("ocr_language", \.ocrLanguage)
                ]
                for (key, keyPath) in optionalStrings where !allowed.contains(key) {
                    if let raw = operation[keyPath: keyPath],
                       raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        operation[keyPath: keyPath] = nil
                    }
                }
            }
            return operation
        }
        return plan
    }

    /// Tolerates reasoning tags, code fences, trailing commas, and prose around the JSON payload.
    nonisolated static func extractJSONObject(from content: String) -> String {
        JSONExtraction.extractPrimaryJSON(from: content)
    }
}
