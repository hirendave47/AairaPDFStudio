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

        var plan = try decodePlan(from: first.content)
        var issues = ModificationPlanValidator.validate(plan,
                                                        document: document,
                                                        ocrAvailable: ocrAvailable,
                                                        ocr: ocr)
        var attempts = 1
        var raw = first.content
        var duration = first.duration

        let blocking = issues.filter { $0.severity == .error }
        if !blocking.isEmpty {
            let retryMessage = PromptLibrary.retryPrompt(
                original: instruction,
                previousResponse: first.content,
                issues: blocking
            )
            let hasSchemaMismatch = blocking.contains {
                $0.message.contains("unsupported parameter") || $0.message.contains("missing required parameter")
            }
            let second = try await client.chat(
                messages: [system, user, .assistant(first.content), .user(retryMessage)],
                jsonSchema: (first.usedStructuredOutput && hasSchemaMismatch) ? nil : schema,
                temperature: min(config.temperature, 0.1),
                maxTokens: config.maxTokens,
                model: activeModel
            )
            attempts = 2
            duration += second.duration
            raw = second.content
            if let repaired = try? decodePlan(from: second.content) {
                let repairedIssues = ModificationPlanValidator.validate(repaired,
                                                                        document: document,
                                                                        ocrAvailable: ocrAvailable,
                                                                        ocr: ocr)
                if repairedIssues.filter({ $0.severity == .error }).count <= blocking.count {
                    plan = repaired
                    issues = repairedIssues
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
            model: first.model,
            duration: duration,
            usage: first.usage,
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

    nonisolated func decodePlan(from content: String) throws -> ModificationPlan {
        let cleaned = Self.extractJSONObject(from: content)
        guard let data = cleaned.data(using: .utf8) else {
            throw EngineFailure(code: "invalid_plan",
                                message: "The model response was not valid UTF-8.", details: nil)
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        do {
            let plan = try decoder.decode(ModificationPlan.self, from: data)
            return Self.normalize(plan)
        } catch {
            AppLogger.log(
                .warning,
                category: "Planner",
                message: "Invalid plan JSON (\(error.localizedDescription)): \(cleaned.prefix(800))",
                containsDocumentText: true
            )
            throw EngineFailure(
                code: "invalid_plan",
                message: "The model did not return a valid modification plan.",
                details: AppLogger.sanitize(String(cleaned.prefix(900)),
                                            allowDocumentText: AppLogger.storeDocumentText)
            )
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

    /// Tolerates code fences and prose around the JSON object.
    nonisolated static func extractJSONObject(from content: String) -> String {
        var text = content.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```") {
            if let firstNewline = text.firstIndex(of: "\n") {
                text = String(text[text.index(after: firstNewline)...])
            }
            if let fence = text.range(of: "```", options: .backwards) {
                text = String(text[..<fence.lowerBound])
            }
        }
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}") else {
            return text
        }
        return String(text[start...end])
    }
}
