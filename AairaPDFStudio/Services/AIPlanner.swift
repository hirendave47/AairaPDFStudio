import CoreGraphics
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
    let toolSteps: Int
    let usedDeterministicCalculation: Bool
    let usedAgentLoop: Bool

    init(plan: ModificationPlan,
         rawResponse: String,
         model: String,
         duration: Double,
         usage: ChatUsage?,
         issues: [PlanIssue],
         attempts: Int,
         usedVisionModel: Bool,
         toolSteps: Int = 0,
         usedDeterministicCalculation: Bool = false,
         usedAgentLoop: Bool = false) {
        self.plan = plan
        self.rawResponse = rawResponse
        self.model = model
        self.duration = duration
        self.usage = usage
        self.issues = issues
        self.attempts = attempts
        self.usedVisionModel = usedVisionModel
        self.toolSteps = toolSteps
        self.usedDeterministicCalculation = usedDeterministicCalculation
        self.usedAgentLoop = usedAgentLoop
    }
}

/// Orchestrates local agentic planning with native tool calling (inspect, search, optional vision,
/// deterministic Python arithmetic, and validate-on-submit), falling back cleanly to thinking-enabled
/// plain JSON planning (and only then pruned `json_schema`) when an endpoint rejects tool calling.
actor AIPlanner {
    typealias CalculationRunner = @Sendable (_ args: [String: JSONValue]) async throws -> JSONValue
    typealias DryRunRunner = @Sendable (_ plan: ModificationPlan) async throws -> PlanExecutionService.DryRunReport

    private let client: OMLXClient
    private let calculationRunner: CalculationRunner?
    private let dryRunRunner: DryRunRunner?

    init(client: OMLXClient,
         calculationRunner: CalculationRunner? = nil,
         dryRunRunner: DryRunRunner? = nil) {
        self.client = client
        self.calculationRunner = calculationRunner
        self.dryRunRunner = dryRunRunner
    }

    func generatePlan(instruction: String,
                      document: PDFDocumentInfo,
                      ocr: [Int: OCRPageResult],
                      ocrAvailable: Bool,
                      sourceURL: URL? = nil,
                      pythonExecutable: String? = nil,
                      ocrLanguage: String = "eng",
                      attachAllScannedImages: Bool = false,
                      maxImageMegapixels: Int = 100,
                      contextLength: Int? = nil,
                      visionContextLength: Int? = nil,
                      enableAgentLoop: Bool = true,
                      maxAgentSteps: Int = 14,
                      onStatus: (@Sendable (String) -> Void)? = nil) async throws -> PlanOutcome {
        let config = await client.currentConfig()
        let visionModel = config.visionModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let pdfDocument = sourceURL.flatMap { PDFDocument(url: $0) }
        let canUseVision = !visionModel.isEmpty && pdfDocument != nil

        let resolvedCalcRunner: CalculationRunner?
        if let calculationRunner {
            resolvedCalcRunner = calculationRunner
        } else if let pythonExecutable, !pythonExecutable.isEmpty {
            resolvedCalcRunner = { args in
                try await PythonBridge.shared.calculate(args, pythonExecutable: pythonExecutable)
            }
        } else {
            resolvedCalcRunner = nil
        }

        let resolvedDryRunRunner: DryRunRunner?
        if let dryRunRunner {
            resolvedDryRunRunner = dryRunRunner
        } else if let sourceURL, let pythonExecutable, !pythonExecutable.isEmpty {
            resolvedDryRunRunner = { plan in
                try await PlanExecutionService.shared.dryRun(
                    plan: plan,
                    sourceURL: sourceURL,
                    pythonExecutable: pythonExecutable,
                    ocrResults: ocr,
                    ocrLanguage: ocrLanguage
                )
            }
        } else {
            resolvedDryRunRunner = nil
        }

        // Attach rendered images up front when explicitly requested by the user (up to 4 scanned pages)
        // or automatically for up to 2 scanned pages whose OCR confidence is below 0.55.
        var attachedPages: [Int] = []
        var imageURLs: [String] = []
        if canUseVision, let pdf = pdfDocument {
            let candidates: [PDFPageInfo]
            if attachAllScannedImages {
                candidates = Array(document.pages.filter { $0.classification == "scanned" || $0.imageCount > 0 }.prefix(4))
            } else {
                candidates = Array(document.pages.filter {
                    $0.classification == "scanned" && (ocr[$0.number]?.averageConfidence ?? 0) < 0.55
                }.prefix(2))
            }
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

        if enableAgentLoop {
            do {
                if let agentOutcome = try await runAgentLoop(
                    instruction: instruction,
                    document: document,
                    ocr: ocr,
                    ocrAvailable: ocrAvailable,
                    pdfDocument: pdfDocument,
                    calcRunner: resolvedCalcRunner,
                    dryRunRunner: resolvedDryRunRunner,
                    visionModel: visionModel,
                    initialAttachedPages: attachedPages,
                    initialImageURLs: imageURLs,
                    maxImageMegapixels: maxImageMegapixels,
                    contextLength: contextLength,
                    visionContextLength: visionContextLength,
                    maxSteps: max(2, maxAgentSteps),
                    onStatus: onStatus
                ) {
                    return finalizeOutcome(agentOutcome, instruction: instruction, document: document,
                                           ocr: ocr, ocrAvailable: ocrAvailable)
                }
            } catch let failure as EngineFailure where failure.code == "tools_unsupported" {
                AppLogger.log(.info, category: "Planner",
                              message: "Endpoint does not support tool calling; falling back to plain-JSON planning.")
                onStatus?("Retrying with plain-JSON planner…")
            }
        }

        let singleShot = try await runSingleShotPlan(
            instruction: instruction,
            document: document,
            ocr: ocr,
            ocrAvailable: ocrAvailable,
            config: config,
            visionModel: visionModel,
            attachedPages: attachedPages,
            imageURLs: imageURLs,
            contextLength: contextLength,
            visionContextLength: visionContextLength,
            onStatus: onStatus
        )
        return finalizeOutcome(singleShot, instruction: instruction, document: document,
                               ocr: ocr, ocrAvailable: ocrAvailable)
    }

    // MARK: - Agentic multi-step planning loop

    private struct CandidatePlan {
        let plan: ModificationPlan
        let rawResponse: String
        let issues: [PlanIssue]
        let blockingCount: Int
        let needsCalc: Bool
        let dryRunFailures: Int
    }

    private func runAgentLoop(instruction: String,
                              document: PDFDocumentInfo,
                              ocr: [Int: OCRPageResult],
                              ocrAvailable: Bool,
                              pdfDocument: PDFDocument?,
                              calcRunner: CalculationRunner?,
                              dryRunRunner: DryRunRunner?,
                              visionModel: String,
                              initialAttachedPages: [Int],
                              initialImageURLs: [String],
                              maxImageMegapixels: Int,
                              contextLength: Int?,
                              visionContextLength: Int?,
                              maxSteps: Int,
                              onStatus: (@Sendable (String) -> Void)?) async throws -> PlanOutcome? {
        var usedVision = !initialImageURLs.isEmpty
        var visionDisabled = visionModel.isEmpty || pdfDocument == nil
        var activeModel: String? = usedVision ? visionModel : nil
        var inspectedPages = Set(initialAttachedPages)
        var includeVisionTool = !visionDisabled
        let includeCalcTool = calcRunner != nil

        var tools = OperationCatalog.agentToolSchemas(
            includeVision: includeVisionTool,
            includeCalculation: includeCalcTool
        )
        let activeContext = usedVision ? (visionContextLength ?? contextLength) : contextLength
        let system = ChatMessage.system(PromptLibrary.systemPrompt(
            for: document,
            instruction: instruction,
            agentMode: true,
            includeVisionTool: includeVisionTool,
            includeCalcTool: includeCalcTool
        ))
        let initialUser = ChatMessage.user(
            PromptLibrary.planUserPrompt(
                instruction: instruction,
                document: document,
                ocr: ocr,
                contextLength: activeContext,
                attachedVisionPages: initialAttachedPages,
                agentMode: true
            ),
            images: initialImageURLs
        )
        var messages: [ChatMessage] = [system, initialUser]

        var attempts = 0
        var toolSteps = 0
        var totalDuration: Double = 0
        var totalUsage: ChatUsage?
        var lastModel = activeModel ?? ""
        var usedDeterministicCalc = false
        var bestCandidate: CandidatePlan?
        var transcript: [String] = []
        var sawAnyToolCall = false
        var dryRunCount = 0
        var memoryCompactions = 0

        func recordCandidate(_ plan: ModificationPlan, raw: String, issues: [PlanIssue], dryRunFailures: Int = 0) {
            let blockingCount = issues.filter { $0.severity == .error }.count
            let needsCalc = !usedDeterministicCalc
                && ModificationPlanValidator.missingDeterministicCalculation(plan: plan, instruction: instruction)
            let candidate = CandidatePlan(
                plan: plan,
                rawResponse: raw,
                issues: issues,
                blockingCount: blockingCount,
                needsCalc: needsCalc,
                dryRunFailures: dryRunFailures
            )
            guard let current = bestCandidate else {
                bestCandidate = candidate
                return
            }
            let candidateRank = (candidate.blockingCount, candidate.needsCalc ? 1 : 0, candidate.dryRunFailures)
            let currentRank = (current.blockingCount, current.needsCalc ? 1 : 0, current.dryRunFailures)
            if candidateRank < currentRank {
                bestCandidate = candidate
            }
        }

        for step in 1...maxSteps {
            try Task.checkCancellation()
            onStatus?(step == 1 ? "Analyzing request…" : "Agent step \(step) of \(maxSteps)…")

            let totalChars = messages.reduce(0) { $0 + $1.content.count + $1.toolCalls.reduce(0) { $0 + $1.arguments.count } }
            if totalChars > 32_000 {
                AppLogger.log(.info, category: "Planner",
                              message: "Step \(step): compacting older context (\(totalChars) chars)")
                Self.compactContextForMemory(in: &messages, aggressive: false)
            }

            let result: ChatResult
            do {
                // Keep native model thinking enabled during planning (no forced json_schema grammar).
                result = try await client.chat(
                    messages: messages,
                    jsonSchema: nil,
                    tools: tools,
                    toolChoice: "auto",
                    model: activeModel,
                    disableThinking: false
                )
            } catch let failure as EngineFailure where failure.code == "prefill_memory_exceeded" && memoryCompactions < 2 {
                memoryCompactions += 1
                AppLogger.log(.warning, category: "Planner",
                              message: "oMLX prefill memory guard triggered at step \(step); compacting older context and retrying.")
                onStatus?("Compacting context for oMLX memory limit…")
                Self.compactContextForMemory(in: &messages, aggressive: true)
                continue
            } catch let failure as EngineFailure
                where usedVision && (failure.code == "vision_unsupported" || failure.code == "model_not_found") {
                AppLogger.log(.warning, category: "Planner",
                              message: "Vision model fallback inside agent loop: \(failure.message)")
                usedVision = false
                visionDisabled = true
                includeVisionTool = false
                activeModel = nil
                tools = OperationCatalog.agentToolSchemas(includeVision: false, includeCalculation: includeCalcTool)
                messages = messages.map { msg in
                    msg.hasImages ? ChatMessage(role: msg.role, content: msg.content) : msg
                }
                continue
            } catch let failure as EngineFailure where failure.code == "tools_unsupported" {
                throw failure
            } catch let failure as EngineFailure where failure.code == "server_error" && step == 1 && !sawAnyToolCall {
                // Some local servers emit a generic 400/500 when `tools` is supplied without mentioning the keyword.
                throw EngineFailure(code: "tools_unsupported", message: failure.message, details: failure.details)
            }

            attempts += 1
            totalDuration += result.duration
            totalUsage = totalUsage + result.usage
            lastModel = result.model

            if !result.toolCalls.isEmpty {
                sawAnyToolCall = true
                messages.append(.assistant(result.content, toolCalls: result.toolCalls))
                var pendingImages: [(page: Int, dataURL: String)] = []

                for call in result.toolCalls {
                    toolSteps += 1
                    let args = call.parsedArguments() ?? [:]
                    let statusLabel = Self.toolStatusDescription(name: call.name, args: args)
                    onStatus?("Step \(step) · \(statusLabel)")
                    transcript.append("[tool:\(call.name)] \(call.arguments.prefix(400))")

                    switch call.name {
                    case "read_page":
                        let pageNum = Self.intValue(args["page"]) ?? 1
                        let hasOCR = !(ocr[pageNum]?.lines.isEmpty ?? true)
                        let includeCoords = Self.boolValue(args["include_coords"]) ?? hasOCR
                        let text = PromptLibrary.formatFullPage(
                            number: pageNum,
                            document: document,
                            ocr: ocr,
                            includeCoords: includeCoords
                        )
                        messages.append(.tool(callID: call.id, name: call.name, content: String(text.prefix(20_000))))

                    case "search_document":
                        let query = (args["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        let mode = (args["match"] as? String)?.lowercased() ?? "exact"
                        let pageSpec = Self.pageSpecValue(args["page"])
                        let payload = Self.executeSearchTool(
                            query: query,
                            pageSpec: pageSpec,
                            mode: mode,
                            document: document,
                            ocr: ocr,
                            pdfDocument: pdfDocument
                        )
                        messages.append(.tool(callID: call.id, name: call.name, content: payload))

                    case "inspect_page_image":
                        let pageNum = Self.intValue(args["page"]) ?? 1
                        if visionDisabled || pdfDocument == nil {
                            messages.append(.tool(callID: call.id, name: call.name,
                                                  content: #"{"error":"No vision model is configured for image inspection."}"#))
                        } else if pageNum < 1 || pageNum > document.pageCount {
                            messages.append(.tool(callID: call.id, name: call.name,
                                                  content: #"{"error":"Page \#(pageNum) is out of range (1..\#(document.pageCount))."}"#))
                        } else if inspectedPages.count >= 4 && !inspectedPages.contains(pageNum) {
                            messages.append(.tool(callID: call.id, name: call.name,
                                                  content: #"{"error":"Image inspection limit reached (max 4 pages per run)."}"#))
                        } else if let pdfPage = pdfDocument?.page(at: pageNum - 1),
                                  let dataURL = OCRService.renderJPEGDataURL(
                                      page: pdfPage,
                                      dpi: 140,
                                      quality: 0.80,
                                      maxMegapixels: min(25, max(1, maxImageMegapixels))
                                  ) {
                            inspectedPages.insert(pageNum)
                            usedVision = true
                            activeModel = visionModel
                            pendingImages.append((pageNum, dataURL))
                            messages.append(.tool(callID: call.id, name: call.name,
                                                  content: #"{"status":"attached","page":\#(pageNum),"note":"See the attached image in the following message."}"#))
                        } else {
                            messages.append(.tool(callID: call.id, name: call.name,
                                                  content: #"{"error":"Failed to render page \#(pageNum)."}"#))
                        }

                    case "calculate_totals":
                        guard let calcRunner else {
                            messages.append(.tool(callID: call.id, name: call.name,
                                                  content: #"{"error":"Calculation engine is unavailable during planning; include a recalculate_totals operation instead."}"#))
                            break
                        }
                        do {
                            let jsonArgs = Self.toJSONValueDict(args)
                            let calcResult = try await calcRunner(jsonArgs)
                            usedDeterministicCalc = true
                            let rendered = Self.encodeJSONValue(calcResult)
                            transcript.append("[calc_result] \(rendered.prefix(600))")
                            messages.append(.tool(callID: call.id, name: call.name, content: rendered))
                        } catch {
                            messages.append(.tool(callID: call.id, name: call.name,
                                                  content: Self.encodeJSONObject(["error": error.localizedDescription])))
                        }

                    case "format_amount":
                        guard let calcRunner else {
                            messages.append(.tool(callID: call.id, name: call.name,
                                                  content: #"{"error":"Formatting engine is unavailable during planning; include a convert_amount_to_words operation instead."}"#))
                            break
                        }
                        do {
                            let baseArgs = Self.toJSONValueDict(args)
                            let wordsArgs = baseArgs.merging(["mode": .string("words")]) { _, new in new }
                            let fmtArgs = baseArgs.merging(["mode": .string("format")]) { _, new in new }
                            async let wordsVal = calcRunner(wordsArgs)
                            async let fmtVal = calcRunner(fmtArgs)
                            let wordsOut = try await wordsVal
                            let fmtOut = try await fmtVal
                            let response: [String: Any] = [
                                "formatted": fmtOut["formatted"]?.stringValue ?? "",
                                "words": wordsOut["words"]?.stringValue ?? ""
                            ]
                            usedDeterministicCalc = true
                            messages.append(.tool(callID: call.id, name: call.name,
                                                  content: Self.encodeJSONObject(response)))
                        } catch {
                            messages.append(.tool(callID: call.id, name: call.name,
                                                  content: Self.encodeJSONObject(["error": error.localizedDescription])))
                        }

                    case "submit_plan":
                        do {
                            let submitted = try decodePlan(from: call.arguments, finishReason: result.finishReason)
                            let issues = ModificationPlanValidator.validate(
                                submitted,
                                document: document,
                                ocrAvailable: ocrAvailable,
                                ocr: ocr,
                                instruction: instruction,
                                alreadyCalculated: usedDeterministicCalc
                            )
                            let blocking = issues.filter { $0.severity == .error }
                            let needsCalc = !usedDeterministicCalc
                                && ModificationPlanValidator.missingDeterministicCalculation(plan: submitted, instruction: instruction)
                            let contentEditTypes: Set<String> = [
                                "replace_text", "remove_text", "add_text", "redact_region",
                                "fill_form", "generate_corrected_draft"
                            ]
                            let lowerInst = instruction.lowercased()
                            let asksForContentEdit = lowerInst.contains("change")
                                || lowerInst.contains("replace")
                                || lowerInst.contains("price")
                                || lowerInst.contains("gst")
                                || lowerInst.contains("total")
                                || lowerInst.contains("edit")
                            let hasContentEdit = submitted.operations.contains { contentEditTypes.contains($0.type) }
                            var extraBlocking: [String] = []
                            if asksForContentEdit && !hasContentEdit {
                                extraBlocking.append("ERROR: Your plan only includes metadata/OCR operations and makes no actual text or price edits to the PDF. Emit `replace_text` operations (with exact cell `bbox` from `read_page`/`search_document`) for every requested change.")
                            }

                            let formattedRaw = call.arguments
                            if blocking.isEmpty && !needsCalc && extraBlocking.isEmpty {
                                if let dryRunRunner, step < maxSteps, dryRunCount < 2 {
                                    dryRunCount += 1
                                    onStatus?("Step \(step) · Verifying plan against PDF…")
                                    if let dryReport = try? await dryRunRunner(submitted), !dryReport.failures.isEmpty {
                                        AppLogger.log(.warning, category: "Planner",
                                                      message: "Step \(step) dry-run found \(dryReport.failures.count) failure(s): \(dryReport.failures.prefix(3).joined(separator: " | "))")
                                        recordCandidate(submitted, raw: formattedRaw, issues: issues,
                                                        dryRunFailures: dryReport.failures.count)
                                        let warnings = issues.filter { $0.severity == .warning }.prefix(4).map { "WARNING: \($0.message)" }
                                        Self.compactOlderSubmitPlans(in: &messages)
                                        messages.append(.tool(callID: call.id, name: call.name, content: Self.encodeJSONObject([
                                            "accepted": false,
                                            "errors": dryReport.failures,
                                            "warnings": warnings,
                                            "instruction": "Dry-run execution against the PDF failed on the items above. Use read_page or search_document to inspect the exact target text/bbox (e.g. pass exact cell bbox to replace_text instead of guessing add_text boxes) and call submit_plan again."
                                        ])))
                                        break
                                    }
                                }
                                recordCandidate(submitted, raw: formattedRaw, issues: issues, dryRunFailures: 0)
                                return PlanOutcome(
                                    plan: submitted,
                                    rawResponse: formattedRaw,
                                    model: lastModel,
                                    duration: totalDuration,
                                    usage: totalUsage,
                                    issues: issues,
                                    attempts: attempts,
                                    usedVisionModel: usedVision,
                                    toolSteps: toolSteps,
                                    usedDeterministicCalculation: usedDeterministicCalc,
                                    usedAgentLoop: true
                                )
                            }
                            recordCandidate(submitted, raw: formattedRaw, issues: issues, dryRunFailures: 0)

                            var feedback = blocking.map { "ERROR\($0.operationID.map { " [\($0)]" } ?? ""): \($0.message)" }
                            feedback.append(contentsOf: extraBlocking)
                            if needsCalc {
                                let hint = includeCalcTool
                                    ? "ERROR: The instruction asks to recalculate totals or tax. Call `calculate_totals` (not mental arithmetic) first, inspect the returned formatted strings, and re-submit the updated plan."
                                    : "ERROR: The instruction asks to recalculate totals or tax. Include a `recalculate_totals` operation with a structured `calculation` object (items with quantity, unit_price, tax_rate, plus tax_mode and currency)."
                                feedback.append(hint)
                            }
                            let warnings = issues.filter { $0.severity == .warning }.prefix(4).map { "WARNING: \($0.message)" }
                            Self.compactOlderSubmitPlans(in: &messages)
                            messages.append(.tool(callID: call.id, name: call.name, content: Self.encodeJSONObject([
                                "accepted": false,
                                "errors": feedback,
                                "warnings": warnings,
                                "instruction": "Fix every error above and call submit_plan again."
                            ])))
                        } catch let failure as EngineFailure {
                            let detail = failure.details ?? failure.message
                            messages.append(.tool(callID: call.id, name: call.name, content: Self.encodeJSONObject([
                                "accepted": false,
                                "errors": [detail],
                                "instruction": "Provide valid JSON arguments with `summary` and a non-empty `operations` array, then call submit_plan again."
                            ])))
                        }

                    default:
                        messages.append(.tool(callID: call.id, name: call.name, content: Self.encodeJSONObject([
                            "error": "Unknown tool '\(call.name)'. Available tools: \(tools.compactMap { ($0["function"] as? [String: Any])?["name"] as? String }.joined(separator: ", "))."
                        ])))
                    }
                }

                if !pendingImages.isEmpty {
                    let labels = pendingImages.map { "page \($0.page)" }.joined(separator: ", ")
                    messages.append(.user(
                        "Attached rendered image(s) for \(labels). Continue inspecting or call `submit_plan`.",
                        images: pendingImages.map(\.dataURL)
                    ))
                }
                continue
            }

            // No tool calls in this turn — check if the model emitted a direct JSON modification plan.
            if let directPlan = try? decodePlan(from: result.content, finishReason: result.finishReason) {
                let issues = ModificationPlanValidator.validate(
                    directPlan,
                    document: document,
                    ocrAvailable: ocrAvailable,
                    ocr: ocr,
                    instruction: instruction,
                    alreadyCalculated: usedDeterministicCalc
                )
                let blocking = issues.filter { $0.severity == .error }
                let needsCalc = !usedDeterministicCalc
                    && ModificationPlanValidator.missingDeterministicCalculation(plan: directPlan, instruction: instruction)
                recordCandidate(directPlan, raw: result.content, issues: issues)
                if blocking.isEmpty && !needsCalc {
                    return PlanOutcome(
                        plan: directPlan,
                        rawResponse: result.content,
                        model: lastModel,
                        duration: totalDuration,
                        usage: totalUsage,
                        issues: issues,
                        attempts: attempts,
                        usedVisionModel: usedVision,
                        toolSteps: toolSteps,
                        usedDeterministicCalculation: usedDeterministicCalc,
                        usedAgentLoop: sawAnyToolCall
                    )
                }
                var repairIssues = blocking
                if needsCalc {
                    let msg = includeCalcTool
                        ? "Your instruction requires recalculating totals or tax. Call `calculate_totals` first, then submit the updated plan with verified values."
                        : "Your instruction requires recalculating totals or tax. Include a `recalculate_totals` operation with a structured `calculation` object."
                    repairIssues.append(PlanIssue(severity: .error, message: msg, operationID: nil))
                }
                messages.append(.assistant(String(result.content.prefix(3_000))))
                messages.append(.user(PromptLibrary.retryPrompt(
                    original: instruction,
                    previousResponse: result.content,
                    issues: repairIssues
                )))
                continue
            }

            // Model replied with plain prose/reasoning instead of a tool call or JSON plan.
            if step == 1 && !sawAnyToolCall {
                // Retry once inside the loop explicitly nudging `submit_plan` or raw JSON;
                // if that still fails we fall through to the single-shot plain/schema fallback.
                messages.append(.assistant(String(result.content.prefix(2_000))))
                messages.append(.user("Please call `submit_plan` (or invoke `search_document` / `calculate_totals` first if needed). Do not reply with prose only."))
                continue
            }
            messages.append(.assistant(String(result.content.prefix(2_000))))
            messages.append(.user("Finalize now by calling `submit_plan` with `summary` and `operations`."))
        }

        if let best = bestCandidate {
            return PlanOutcome(
                plan: best.plan,
                rawResponse: best.rawResponse,
                model: lastModel,
                duration: totalDuration,
                usage: totalUsage,
                issues: best.issues,
                attempts: attempts,
                usedVisionModel: usedVision,
                toolSteps: toolSteps,
                usedDeterministicCalculation: usedDeterministicCalc,
                usedAgentLoop: sawAnyToolCall
            )
        }

        // One concise wrap-up call with pruned schema if the agent exhausted all tool steps without submitting.
        if sawAnyToolCall {
            onStatus?("Finalizing modification plan…")
            messages.append(.user("Tool budget reached. Return the complete final modification plan now as a single raw JSON object with `schema_version`, `summary`, and `operations`."))
            let finalResult = try await client.chat(
                messages: messages,
                jsonSchema: OperationCatalog.planJSONSchema(for: document, instruction: instruction),
                model: activeModel,
                disableThinking: false
            )
            attempts += 1
            totalDuration += finalResult.duration
            totalUsage = totalUsage + finalResult.usage
            let plan = try decodePlan(from: finalResult.content, finishReason: finalResult.finishReason)
            let issues = ModificationPlanValidator.validate(
                plan,
                document: document,
                ocrAvailable: ocrAvailable,
                ocr: ocr,
                instruction: instruction,
                alreadyCalculated: usedDeterministicCalc
            )
            return PlanOutcome(
                plan: plan,
                rawResponse: finalResult.content,
                model: finalResult.model,
                duration: totalDuration,
                usage: totalUsage,
                issues: issues,
                attempts: attempts,
                usedVisionModel: usedVision,
                toolSteps: toolSteps,
                usedDeterministicCalculation: usedDeterministicCalc,
                usedAgentLoop: true
            )
        }

        return nil
    }

    // MARK: - Single-shot fallback (thinking enabled, plain JSON first, pruned schema on decode failure)

    private func runSingleShotPlan(instruction: String,
                                   document: PDFDocumentInfo,
                                   ocr: [Int: OCRPageResult],
                                   ocrAvailable: Bool,
                                   config: AIConfig,
                                   visionModel: String,
                                   attachedPages: [Int],
                                   imageURLs: [String],
                                   contextLength: Int?,
                                   visionContextLength: Int?,
                                   onStatus: (@Sendable (String) -> Void)?) async throws -> PlanOutcome {
        let system = ChatMessage.system(PromptLibrary.systemPrompt(
            for: document,
            instruction: instruction,
            agentMode: false
        ))
        let prunedSchema = OperationCatalog.planJSONSchema(for: document, instruction: instruction)
        var usedVision = !imageURLs.isEmpty
        var activeModel: String? = usedVision ? visionModel : nil
        let initialContext = usedVision ? (visionContextLength ?? contextLength) : contextLength
        var user = ChatMessage.user(
            PromptLibrary.planUserPrompt(
                instruction: instruction,
                document: document,
                ocr: ocr,
                contextLength: initialContext,
                attachedVisionPages: attachedPages,
                agentMode: false
            ),
            images: imageURLs
        )

        onStatus?("Generating modification plan…")
        let first: ChatResult
        do {
            // Plain JSON with thinking enabled first to avoid grammar degradation on large anyOf unions.
            first = try await client.chat(
                messages: [system, user],
                jsonSchema: nil,
                model: activeModel,
                disableThinking: false
            )
        } catch let failure as EngineFailure where usedVision && (failure.code == "vision_unsupported" || failure.code == "model_not_found") {
            AppLogger.log(.warning, category: "Planner", message: "Vision model fallback triggered: \(failure.message)")
            usedVision = false
            activeModel = nil
            user = ChatMessage.user(PromptLibrary.planUserPrompt(
                instruction: instruction,
                document: document,
                ocr: ocr,
                contextLength: contextLength,
                agentMode: false
            ))
            first = try await client.chat(
                messages: [system, user],
                jsonSchema: nil,
                disableThinking: false
            )
        }

        var currentResult = first
        var attempts = 1
        var raw = first.content
        var duration = first.duration
        var usage = first.usage
        var plan: ModificationPlan

        do {
            plan = try decodePlan(from: currentResult.content, finishReason: currentResult.finishReason)
        } catch let firstFailure as EngineFailure {
            AppLogger.log(
                .warning,
                category: "Planner",
                message: "Plain-JSON plan decode failed; retrying with structured JSON schema",
                containsDocumentText: false
            )
            onStatus?("Retrying with structured schema…")
            let retryMessages: [ChatMessage]
            if currentResult.finishReason == "length" {
                retryMessages = [system, user]
            } else {
                let repairPrompt = PromptLibrary.decodeRetryPrompt(
                    original: instruction,
                    previousResponse: currentResult.content,
                    reason: firstFailure.details ?? firstFailure.message
                )
                retryMessages = [system, user, .assistant(String(currentResult.content.prefix(2_000))), .user(repairPrompt)]
            }
            let retryResult: ChatResult
            do {
                retryResult = try await client.chat(
                    messages: retryMessages,
                    jsonSchema: prunedSchema,
                    model: activeModel,
                    disableThinking: false
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let retryFailure as EngineFailure where retryFailure.code == "empty_completion" {
                throw firstFailure
            }
            attempts += 1
            duration += retryResult.duration
            usage = usage + retryResult.usage
            raw = retryResult.content
            currentResult = retryResult
            plan = try decodePlan(from: retryResult.content, finishReason: retryResult.finishReason)
        }

        var issues = ModificationPlanValidator.validate(
            plan,
            document: document,
            ocrAvailable: ocrAvailable,
            ocr: ocr,
            instruction: instruction
        )
        let blocking = issues.filter { $0.severity == .error }
        let needsCalcRetry = ModificationPlanValidator.missingDeterministicCalculation(plan: plan, instruction: instruction)
        if !blocking.isEmpty || needsCalcRetry {
            onStatus?("Refining plan after validation…")
            var retryIssues = blocking
            if needsCalcRetry {
                retryIssues.append(PlanIssue(
                    severity: .error,
                    message: "The instruction asks to recalculate totals or tax, so include a recalculate_totals operation with a structured calculation object (items with description, quantity, unit_price, tax_rate, plus tax_mode and currency) instead of computing totals in warnings or prose.",
                    operationID: nil
                ))
            }
            let retryMessage = PromptLibrary.retryPrompt(
                original: instruction,
                previousResponse: currentResult.content,
                issues: retryIssues
            )
            let second = try await client.chat(
                messages: [system, user, .assistant(String(currentResult.content.prefix(3_000))), .user(retryMessage)],
                jsonSchema: nil,
                model: activeModel,
                disableThinking: false
            )
            attempts += 1
            duration += second.duration
            usage = usage + second.usage
            if let repaired = try? decodePlan(from: second.content, finishReason: second.finishReason) {
                let repairedIssues = ModificationPlanValidator.validate(
                    repaired,
                    document: document,
                    ocrAvailable: ocrAvailable,
                    ocr: ocr,
                    instruction: instruction
                )
                let repairedBlocking = repairedIssues.filter { $0.severity == .error }
                let repairedNeedsCalc = ModificationPlanValidator.missingDeterministicCalculation(plan: repaired, instruction: instruction)
                let improved: Bool
                if !blocking.isEmpty {
                    improved = repairedBlocking.count < blocking.count
                        || (repairedBlocking.count == blocking.count && (!repairedNeedsCalc || !needsCalcRetry))
                } else {
                    improved = repairedBlocking.isEmpty && !repairedNeedsCalc
                }
                if improved {
                    plan = repaired
                    issues = repairedIssues
                    currentResult = second
                    raw = second.content
                }
            }
        }

        return PlanOutcome(
            plan: plan,
            rawResponse: raw,
            model: currentResult.model,
            duration: duration,
            usage: usage,
            issues: issues,
            attempts: attempts,
            usedVisionModel: usedVision
        )
    }

    private func finalizeOutcome(_ outcome: PlanOutcome,
                                 instruction: String,
                                 document: PDFDocumentInfo,
                                 ocr: [Int: OCRPageResult],
                                 ocrAvailable: Bool) -> PlanOutcome {
        var plan = outcome.plan
        var issues = outcome.issues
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
            issues = ModificationPlanValidator.validate(
                plan,
                document: document,
                ocrAvailable: ocrAvailable,
                ocr: ocr,
                instruction: instruction,
                alreadyCalculated: outcome.usedDeterministicCalculation
            )
            issues.append(PlanIssue(
                severity: .warning,
                message: "The model omitted the target text, so the quoted text from your instruction was used. Please confirm it is correct.",
                operationID: plan.operations.first?.id
            ))
        }
        return PlanOutcome(
            plan: plan,
            rawResponse: outcome.rawResponse,
            model: outcome.model,
            duration: outcome.duration,
            usage: outcome.usage,
            issues: issues,
            attempts: outcome.attempts,
            usedVisionModel: outcome.usedVisionModel,
            toolSteps: outcome.toolSteps,
            usedDeterministicCalculation: outcome.usedDeterministicCalculation,
            usedAgentLoop: outcome.usedAgentLoop
        )
    }

    // MARK: - Local read-only tool helpers

    nonisolated static func executeSearchTool(query: String,
                                              pageSpec: PageSpec?,
                                              mode: String,
                                              document: PDFDocumentInfo,
                                              ocr: [Int: OCRPageResult],
                                              pdfDocument: PDFDocument?,
                                              maxMatches: Int = 40) -> String {
        guard !query.isEmpty else {
            return #"{"error":"query must be non-empty"}"#
        }
        var dummyOp = PlanOperation(id: "search", type: "remove_text")
        dummyOp.pages = pageSpec ?? .string("all")
        let targetPages = ModificationPlanValidator.targetPages(dummyOp, pageCount: max(1, document.pageCount))
        let pageSet = Set(targetPages)
        var matches: [[String: Any]] = []
        var nativeMatchedPages = Set<Int>()
        var truncated = false

        func roundedBox(_ rect: CGRect) -> [Double] {
            [
                round(rect.minX * 10) / 10,
                round(rect.minY * 10) / 10,
                round(rect.maxX * 10) / 10,
                round(rect.maxY * 10) / 10
            ]
        }

        if let pdfDocument, mode != "regex" {
            let selections = pdfDocument.findString(query, withOptions: [.caseInsensitive])
            for selection in selections {
                for pdfPage in selection.pages {
                    let pageNumber = pdfDocument.index(for: pdfPage) + 1
                    guard pageSet.contains(pageNumber) else { continue }
                    let rawBounds = selection.bounds(for: pdfPage)
                    guard rawBounds.width > 0.5, rawBounds.height > 0.5 else { continue }
                    let pageSize = OCRService.displayPageSize(for: pdfPage)
                    let upright = rawBounds.applying(pdfPage.transform(for: .mediaBox))
                    let topLeft = CGRect(
                        x: upright.minX,
                        y: pageSize.height - upright.maxY,
                        width: upright.width,
                        height: upright.height
                    )
                    nativeMatchedPages.insert(pageNumber)
                    if matches.count >= maxMatches {
                        truncated = true
                        continue
                    }
                    let lineContext = (selection.copy() as? PDFSelection).flatMap { copy -> String? in
                        copy.extendForLineBoundaries()
                        return copy.string?.trimmingCharacters(in: .whitespacesAndNewlines)
                    } ?? query
                    matches.append([
                        "page": pageNumber,
                        "source": "native",
                        "matched_text": selection.string ?? query,
                        "bbox": roundedBox(topLeft),
                        "row_text": String(lineContext.prefix(220))
                    ])
                }
            }
        }

        for page in targetPages where !nativeMatchedPages.contains(page) {
            guard let ocrPage = ocr[page], !ocrPage.lines.isEmpty else { continue }
            let rows = PromptLibrary.groupOCRLinesIntoRows(ocrPage.lines, page: page)
            let rects = PlanHighlightResolver.matchRects(target: query, in: ocrPage, mode: mode, preferSpan: true)
            for rect in rects {
                if matches.count >= maxMatches {
                    truncated = true
                    continue
                }
                let nearestRow = rows.min { abs($0.unionRect.midY - rect.midY) < abs($1.unionRect.midY - rect.midY) }
                matches.append([
                    "page": page,
                    "source": "ocr",
                    "matched_text": query,
                    "bbox": roundedBox(rect),
                    "row": nearestRow?.label ?? "",
                    "row_text": String((nearestRow?.formatted(includeCoords: false) ?? "").prefix(220))
                ])
            }
        }

        if matches.isEmpty && mode != "regex" {
            let isNumeric = query.rangeOfCharacter(from: .decimalDigits) != nil
            func normalizeOCR(_ s: String) -> String {
                var out = s.lowercased()
                    .replacingOccurrences(of: ",", with: "")
                    .replacingOccurrences(of: " ", with: "")
                if isNumeric {
                    out = out
                        .replacingOccurrences(of: ".", with: "")
                        .replacingOccurrences(of: "o", with: "0")
                        .replacingOccurrences(of: "i", with: "1")
                        .replacingOccurrences(of: "l", with: "1")
                        .replacingOccurrences(of: "s", with: "5")
                        .replacingOccurrences(of: "b", with: "8")
                }
                return out
            }
            let normQuery = normalizeOCR(query)
            if normQuery.count >= 3 {
                for page in targetPages {
                    guard let ocrPage = ocr[page], !ocrPage.lines.isEmpty else { continue }
                    let rows = PromptLibrary.groupOCRLinesIntoRows(ocrPage.lines, page: page)
                    for line in ocrPage.lines {
                        for word in line.words {
                            let normWord = normalizeOCR(word.text)
                            if normWord == normQuery || (normQuery.count >= 4 && normWord.contains(normQuery)) {
                                if matches.count >= maxMatches {
                                    truncated = true
                                    break
                                }
                                let rect = word.rect
                                let nearestRow = rows.min { abs($0.unionRect.midY - rect.midY) < abs($1.unionRect.midY - rect.midY) }
                                matches.append([
                                    "page": page,
                                    "source": "ocr_fuzzy",
                                    "fuzzy_match": true,
                                    "ocr_text": word.text,
                                    "bbox": roundedBox(rect),
                                    "row": nearestRow?.label ?? "",
                                    "row_text": String((nearestRow?.formatted(includeCoords: false) ?? "").prefix(220))
                                ])
                            }
                        }
                    }
                }
            }
        }

        var response: [String: Any] = [
            "query": query,
            "match_mode": mode,
            "count": matches.count,
            "matches": matches
        ]
        if truncated {
            response["truncated"] = true
            response["note"] = "Showing first \(maxMatches) matches; narrow `page` or `query` to see more."
        } else if matches.count > 1 {
            response["note"] = "Multiple matches found. Pass a match's `bbox` on `replace_text` to change only that occurrence, or omit `bbox` to replace every match on that page."
        }
        return encodeJSONObject(response)
    }

    private static func compactContextForMemory(in messages: inout [ChatMessage], aggressive: Bool) {
        compactOlderSubmitPlans(in: &messages)
        // Preserve system prompt (0), initial user prompt (1), and the most recent tail of turns.
        let keepTail = aggressive ? 2 : 4
        let upperBound = max(2, messages.count - keepTail)
        guard upperBound > 2 else { return }

        for idx in 2..<upperBound {
            let msg = messages[idx]
            if msg.role == "tool",
               let toolName = msg.toolName,
               (toolName == "read_page" || toolName == "search_document" || aggressive),
               msg.content.count > 450 {
                let note = #"{"compacted":true,"note":"Earlier \#(toolName) output compacted to fit oMLX memory; re-call if needed."}"#
                messages[idx] = .tool(callID: msg.toolCallID ?? "", name: toolName, content: note)
            } else if aggressive && msg.hasImages {
                messages[idx] = ChatMessage(
                    role: msg.role,
                    content: msg.content,
                    imageDataURLs: [],
                    toolCalls: msg.toolCalls,
                    toolCallID: msg.toolCallID,
                    toolName: msg.toolName
                )
            }
        }
    }

    private static func compactOlderSubmitPlans(in messages: inout [ChatMessage]) {
        // Keep the latest assistant turn intact; replace earlier large submit_plan argument payloads
        // so repeated validation/dry-run retries don't bloat oMLX's KV cache.
        guard let lastAssistantIdx = messages.lastIndex(where: { $0.role == "assistant" }) else { return }
        for idx in 0..<lastAssistantIdx {
            let msg = messages[idx]
            if msg.role == "assistant" && msg.toolCalls.contains(where: { $0.name == "submit_plan" && $0.arguments.count > 400 }) {
                let compactedCalls = msg.toolCalls.map { call -> ToolCall in
                    guard call.name == "submit_plan", call.arguments.count > 400 else { return call }
                    return ToolCall(id: call.id, name: call.name, arguments: #"{"summary":"[superseded draft]"}"#)
                }
                messages[idx] = .assistant(msg.content, toolCalls: compactedCalls)
            }
        }
    }

    private static func toolStatusDescription(name: String, args: [String: Any]) -> String {
        switch name {
        case "read_page":
            let page = intValue(args["page"]) ?? 1
            return "Reading page \(page)…"
        case "search_document":
            let q = ((args["query"] as? String) ?? "").prefix(28)
            return q.isEmpty ? "Searching document…" : "Searching “\(q)”…"
        case "inspect_page_image":
            let page = intValue(args["page"]) ?? 1
            return "Inspecting page \(page) image…"
        case "calculate_totals":
            return "Calculating totals in Python…"
        case "format_amount":
            return "Formatting amount in Python…"
        case "submit_plan":
            return "Validating proposed plan…"
        default:
            return "Running \(name)…"
        }
    }

    private static func intValue(_ raw: Any?) -> Int? {
        if let n = raw as? Int { return n }
        if let d = raw as? Double, d.isFinite { return Int(d.rounded()) }
        if let s = raw as? String { return Int(s.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return nil
    }

    private static func boolValue(_ raw: Any?) -> Bool? {
        if let b = raw as? Bool { return b }
        if let s = raw as? String {
            switch s.lowercased() {
            case "true", "1", "yes": return true
            case "false", "0", "no": return false
            default: return nil
            }
        }
        return nil
    }

    private static func pageSpecValue(_ raw: Any?) -> PageSpec? {
        if let n = raw as? Int { return .single(n) }
        if let d = raw as? Double, d.isFinite { return .single(Int(d.rounded())) }
        if let s = raw as? String { return PageSpec.fromUserInput(s) }
        if let arr = raw as? [Int] { return arr.isEmpty ? nil : .list(arr) }
        return nil
    }

    private static func toJSONValueDict(_ dict: [String: Any]) -> [String: JSONValue] {
        guard JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict),
              let decoded = try? JSONDecoder().decode([String: JSONValue].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private static func encodeJSONValue(_ value: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(value),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }

    nonisolated private static func encodeJSONObject(_ object: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }

    // MARK: - Analysis & explanation

    func analyzeDocument(document: PDFDocumentInfo,
                         ocr: [Int: OCRPageResult],
                         contextLength: Int? = nil,
                         streaming: Bool = false,
                         onDelta: @escaping @Sendable (String) -> Void) async throws -> ChatResult {
        let messages: [ChatMessage] = [
            .system(PromptLibrary.analyzeSystemPrompt()),
            .user(PromptLibrary.analyzeUserPrompt(
                document: document,
                ocr: ocr,
                contextLength: contextLength
            ))
        ]
        if streaming {
            return try await client.streamChat(messages: messages, onDelta: onDelta)
        }
        let result = try await client.chat(messages: messages)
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
                 streaming: Bool = false,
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
        let messages: [ChatMessage] = [.system(PromptLibrary.explainSystemPrompt()), message]
        if streaming {
            return try await client.streamChat(messages: messages, onDelta: onDelta)
        }
        let result = try await client.chat(messages: messages)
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
            ? "Response was truncated at the backend's max_tokens limit (adjust the model limit in oMLX). "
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
        plan.operations = deduplicateIdempotentOperations(plan.operations)
        return plan
    }

    nonisolated private static let idempotentOperationTypes: Set<String> = [
        "add_searchable_text", "run_ocr", "extract_text", "extract_tables",
        "compress", "recalculate_totals", "convert_amount_to_words", "extract_pages"
    ]

    nonisolated private static func deduplicateIdempotentOperations(_ operations: [PlanOperation]) -> [PlanOperation] {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        var seenFingerprints = Set<String>()
        var result: [PlanOperation] = []
        result.reserveCapacity(operations.count)

        for operation in operations {
            guard idempotentOperationTypes.contains(operation.type),
                  let fingerprint = canonicalFingerprint(for: operation, encoder: encoder) else {
                result.append(operation)
                continue
            }
            if seenFingerprints.insert(fingerprint).inserted {
                result.append(operation)
            }
        }
        return result
    }

    nonisolated private static func canonicalFingerprint(for operation: PlanOperation, encoder: JSONEncoder) -> String? {
        guard let data = try? encoder.encode(operation),
              var dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        for ignored in ["id", "rationale", "requires_review", "unknown_keys"] {
            dict.removeValue(forKey: ignored)
        }
        dict = dict.filter { !($0.value is NSNull) }
        if let page = dict.removeValue(forKey: "page"), dict["pages"] == nil {
            dict["pages"] = "\(page)"
        } else if let pages = dict["pages"] as? Int {
            dict["pages"] = "\(pages)"
        } else if let pages = dict["pages"] as? String {
            dict["pages"] = pages.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        if operation.type == "add_searchable_text" || operation.type == "run_ocr" {
            let lang = (dict["language"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            dict["language"] = (lang?.isEmpty == false) ? lang! : "eng"
        }
        if operation.type == "run_ocr" {
            if dict["pages"] == nil { dict["pages"] = "all" }
            if dict["dpi"] == nil { dict["dpi"] = 300 }
        } else if operation.type == "extract_text" || operation.type == "extract_tables" {
            if dict["pages"] == nil { dict["pages"] = "all" }
        } else if operation.type == "compress" {
            let level = (dict["level"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            dict["level"] = (level?.isEmpty == false) ? level! : "lossless"
        }
        guard let canonical = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]) else {
            return nil
        }
        return String(data: canonical, encoding: .utf8)
    }

    /// Tolerates reasoning tags, code fences, trailing commas, and prose around the JSON payload.
    nonisolated static func extractJSONObject(from content: String) -> String {
        JSONExtraction.extractPrimaryJSON(from: content)
    }
}
