import Foundation

struct PlanOutcome: Sendable {
    let plan: ModificationPlan
    let rawResponse: String
    let model: String
    let duration: Double
    let usage: ChatUsage?
    let issues: [PlanIssue]
    let attempts: Int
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
                      ocrAvailable: Bool) async throws -> PlanOutcome {
        let system = ChatMessage.system(PromptLibrary.systemPrompt())
        let user = ChatMessage.user(PromptLibrary.planUserPrompt(instruction: instruction,
                                                                 document: document, ocr: ocr))
        let schema = OperationCatalog.planJSONSchema()

        let first = try await client.chat(messages: [system, user], jsonSchema: schema,
                                          temperature: 0)
        var plan = try decodePlan(from: first.content)
        var issues = ModificationPlanValidator.validate(plan, document: document,
                                                        ocrAvailable: ocrAvailable)
        var attempts = 1
        var raw = first.content
        var duration = first.duration

        let blocking = issues.filter { $0.severity == .error }
        if !blocking.isEmpty && attempts < 2 {
            let retryMessage = PromptLibrary.retryPrompt(original: instruction,
                                                         previousResponse: first.content,
                                                         issues: blocking)
            let second = try await client.chat(messages: [system, user, .assistant(first.content),
                                                          .user(retryMessage)],
                                               jsonSchema: schema, temperature: 0)
            attempts = 2
            duration += second.duration
            raw = second.content
            if let repaired = try? decodePlan(from: second.content) {
                let repairedIssues = ModificationPlanValidator.validate(repaired,
                                                                        document: document,
                                                                        ocrAvailable: ocrAvailable)
                if repairedIssues.filter({ $0.severity == .error }).count
                    <= blocking.count {
                    plan = repaired
                    issues = repairedIssues
                }
            }
        }

        // Final safety net: a local model may still omit the target text. The
        // user's instruction is authoritative, so a single clearly quoted string
        // can fill the gap — but the repair is flagged for review and the plan is
        // revalidated before anything can be executed.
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
            let preserved = issues.filter { $0.severity != .error }
            issues = ModificationPlanValidator.validate(plan, document: document,
                                                        ocrAvailable: ocrAvailable) + preserved
            issues.append(PlanIssue(severity: .warning,
                                    message: "The model omitted the target text, so the quoted text from your instruction was used. Please confirm it is correct.",
                                    operationID: plan.operations.first?.id))
        }

        return PlanOutcome(plan: plan, rawResponse: raw, model: first.model,
                           duration: duration, usage: first.usage, issues: issues,
                           attempts: attempts)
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

    func explain(plan: ModificationPlan, instruction: String,
                 onDelta: @escaping @Sendable (String) -> Void) async throws -> ChatResult {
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
        return try await client.streamChat(messages: [.system(PromptLibrary.explainSystemPrompt()),
                                                      message],
                                           onDelta: onDelta)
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
            FileHandle.standardError.write(Data("[planner] invalid plan JSON: \(cleaned.prefix(1500))\n--- decode error: \(error)\n".utf8))
            throw EngineFailure(code: "invalid_plan",
                                message: "The model did not return a valid modification plan.",
                                details: String(cleaned.prefix(900)))
        }
    }

    /// Repairs harmless parameter aliases local models commonly emit. This only
    /// fills gaps that have an unambiguous meaning; every value is still
    /// validated afterwards.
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
                }
            default:
                break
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
