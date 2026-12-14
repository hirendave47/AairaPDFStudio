import AppKit
import Foundation
import PDFKit
import UniformTypeIdentifiers

enum ConnectionState: Equatable {
    case unknown
    case connecting
    case connected(models: Int, latency: Double)
    case failed(String)

    var label: String {
        switch self {
        case .unknown: return "Not checked"
        case .connecting: return "Connecting…"
        case .connected(let models, let latency):
            return String(format: "%d models · %.0f ms", models, latency * 1000)
        case .failed: return "Unavailable"
        }
    }
}

struct RecentDocument: Codable, Identifiable, Hashable {
    var id: String { path }
    let path: String
    let lastOpened: Date
    let pageCount: Int
}

@MainActor
final class AppState: ObservableObject {
    // MARK: - Published state
    @Published var documentURL: URL?
    @Published var document: PDFDocument?
    @Published var documentInfo: PDFDocumentInfo?
    @Published var inspectionWarnings: [String] = []
    @Published var ocrResults: [Int: OCRPageResult] = [:]
    @Published var instruction: String = ""
    @Published var plan: ModificationPlan?
    @Published var planIssues: [PlanIssue] = []
    @Published var enabledOperationIDs: Set<String> = []
    @Published var aiModels: [AIModel] = []
    @Published var connectionState: ConnectionState = .unknown
    @Published var logs: [ProcessingLogEntry] = []
    @Published var aiTurns: [AITurn] = []
    @Published var executionResult: ExecutionResult?
    @Published var modifiedDocument: PDFDocument?
    @Published var validationReport: ValidationReport?
    @Published var comparisonMode = false
    @Published var currentPage = 1
    @Published var recentDocuments: [RecentDocument] = []
    @Published var explainText = ""
    @Published var isExplaining = false
    @Published var lastExportURL: URL?
    @Published var planSource: String = ""
    @Published var showLogs = false
    @Published var showPlanDetails = false

    @Published var isImporting = false
    @Published var isInspecting = false
    @Published var isRunningOCR = false
    @Published var isPlanning = false
    @Published var isExecuting = false
    @Published var isExporting = false
    @Published var progressMessage: String?
    @Published var ocrProgress: (done: Int, total: Int)?

    @Published var errorMessage: String?
    @Published var showError = false
    @Published var toastMessage: String?

    // History for undo / redo (deterministic re-execution from the original)
    @Published private(set) var appliedPlans: [ModificationPlan] = []
    private var redoPlans: [ModificationPlan] = []

    // MARK: - Collaborators
    let settingsStore: SettingsStore
    let dependencies = DependencyManager()
    private let ocrService = OCRService()
    private var workTask: Task<Void, Never>?
    private var job: WorkspaceJob?

    var settings: AppSettings {
        get { settingsStore.settings }
        set { settingsStore.settings = newValue }
    }

    var canUndo: Bool { !appliedPlans.isEmpty }
    var canRedo: Bool { !redoPlans.isEmpty }
    var hasModifications: Bool { executionResult != nil }

    var effectivePython: String {
        PythonBridge.resolvePythonExecutable(preferred: settings.pythonExecutable)
    }

    var selectedModel: String { settings.ai.reasoningModel }
    var selectedVisionModel: String { settings.ai.visionModel }

    var currentJobDirectory: URL? { job?.directory }
    var currentOutputURL: URL? { executionResult?.outputURL }

    init(settingsStore: SettingsStore? = nil) {
        self.settingsStore = settingsStore ?? SettingsStore()
        loadRecentDocuments()
        log(.info, "App", "Aaira PDF Studio ready · engine: \(effectivePython)")
    }

    // MARK: - Bootstrap

    func bootstrap() async {
        await dependencies.refresh(pythonPreference: settings.pythonExecutable.isEmpty
                                   ? nil : settings.pythonExecutable)
        await refreshModels()
        if settings.tempRetentionDays > 0 {
            let removed = (try? await WorkspaceManager.shared.cleanupOlderThan(days: settings.tempRetentionDays)) ?? 0
            if removed > 0 { log(.debug, "Workspace", "Removed \(removed) expired job folder(s)") }
        }
    }

    func refreshModels() async {
        connectionState = .connecting
        let client = OMLXClient(config: settings.ai, localOnly: settings.localOnlyNetworking)
        do {
            let report = try await client.healthCheck()
            aiModels = report.models
            connectionState = .connected(models: report.modelCount, latency: report.latency)
            log(.success, "oMLX", "Connected to \(settings.ai.baseURLString) · \(report.modelCount) models")

            if settings.ai.reasoningModel.isEmpty, let first = report.models.first(where: { !$0.isVisionCapable }) ?? report.models.first {
                settingsStore.update { $0.ai.reasoningModel = first.id }
            }
            if settings.ai.visionModel.isEmpty, let vision = report.models.first(where: \.isVisionCapable) {
                settingsStore.update { $0.ai.visionModel = vision.id }
            }
        } catch {
            connectionState = .failed(error.localizedDescription)
            log(.warning, "oMLX", "Connection failed: \(error.localizedDescription)")
        }
    }

    func updateAIConfig(_ mutate: (inout AIConfig) -> Void) {
        settingsStore.update { mutate(&$0.ai) }
    }

    // MARK: - Document import

    func importDocument(url: URL) {
        guard !isInspecting, !isRunningOCR else {
            log(.warning, "Import", "A document operation is already running")
            return
        }
        workTask?.cancel()
        workTask = Task { await self.openDocument(url: url) }
    }

    func presentOpenPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.title = "Open a PDF"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        importDocument(url: url)
    }

    func openDocument(url: URL) async {
        isImporting = true
        progressMessage = "Importing \(url.lastPathComponent)"
        defer { isImporting = false; progressMessage = nil }

        resetDocumentState()
        documentURL = url
        log(.info, "Import", "Opening \(url.lastPathComponent)")

        guard let pdf = PDFDocument(url: url) else {
            present(error: EngineFailure(code: "unreadable_pdf",
                                         message: "This file could not be opened as a PDF.",
                                         details: url.path))
            documentURL = nil
            return
        }
        document = pdf
        isInspecting = true
        let start = Date()
        do {
            let outcome = try await PDFInspectionService.shared.inspect(
                url: url,
                pythonExecutable: effectivePython,
                maxSizeMB: settings.maxPDFSizeMB,
                maxPages: settings.maxPageCount)
            documentInfo = outcome.info
            inspectionWarnings = outcome.warnings
            isInspecting = false
            log(.success, "Inspect",
                "\(outcome.info.pageCount) pages · \(outcome.info.classificationLabel) · \(outcome.info.fileSizeLabel) · \(String(format: "%.0f ms", outcome.duration * 1000))")
            for warning in outcome.warnings { log(.warning, "Inspect", warning) }
            addRecent(url: url, pageCount: outcome.info.pageCount)

            try? await ensureJob(for: url)

            if outcome.info.needsOCR {
                log(.info, "OCR", "Document contains scanned pages; running Apple Vision OCR")
                await runOCR()
            }
        } catch {
            isInspecting = false
            present(error: error)
            log(.error, "Inspect", error.localizedDescription)
            document = nil
            documentInfo = nil
            documentURL = nil
        }
        _ = start
    }

    private func ensureJob(for url: URL) async throws {
        if job == nil || job?.sourceURL != url {
            job = try await WorkspaceManager.shared.createJob(sourceURL: url)
            log(.debug, "Workspace", "Job workspace: \(job?.directory.lastPathComponent ?? "-")")
        }
    }

    func closeDocument() {
        workTask?.cancel()
        resetDocumentState()
    }

    private func resetDocumentState() {
        documentInfo = nil
        document = nil
        documentURL = nil
        ocrResults = [:]
        plan = nil
        planIssues = []
        enabledOperationIDs = []
        executionResult = nil
        modifiedDocument = nil
        validationReport = nil
        comparisonMode = false
        explainText = ""
        appliedPlans = []
        redoPlans = []
        currentPage = 1
        job = nil
        inspectionWarnings = []
    }

    // MARK: - OCR

    func runOCR(pages: [Int]? = nil) async {
        guard let document, let info = documentInfo, let url = documentURL else { return }
        guard !isRunningOCR else { return }
        isRunningOCR = true
        defer { isRunningOCR = false; ocrProgress = nil; progressMessage = nil }

        let targets = pages ?? info.pages.filter { $0.classification == "scanned" || $0.classification == "hybrid" }.map(\.number)
        guard !targets.isEmpty else {
            log(.info, "OCR", "No scanned pages to recognise")
            return
        }
        ocrProgress = (0, targets.count)
        log(.info, "OCR", "Starting Apple Vision OCR on \(targets.count) page(s)")

        for (index, pageNumber) in targets.enumerated() {
            if Task.isCancelled { break }
            guard let page = document.page(at: pageNumber - 1) else { continue }
            progressMessage = "OCR page \(pageNumber) of \(targets.count)"
            do {
                var result = try await ocrService.recognize(page: page, pageNumber: pageNumber,
                                                            languages: settings.ocrLanguages,
                                                            dpi: CGFloat(settings.ocrDPI))
                if result.isLowConfidence, settings.preferredOCREngine == "vision" {
                    log(.warning, "OCR", "Page \(pageNumber) confidence \(String(format: "%.2f", result.averageConfidence)); trying Tesseract")
                    if let fallback = try? await ocrService.recognizeWithTesseract(
                        pdfPath: url.path, pageNumber: pageNumber,
                        pythonExecutable: effectivePython,
                        language: Self.tesseractLanguage(from: settings.ocrLanguages)) {
                        if fallback.averageConfidence >= result.averageConfidence {
                            result = fallback
                        }
                    }
                }
                ocrResults[pageNumber] = result
                log(.success, "OCR",
                    "Page \(pageNumber): \(result.lines.count) lines · confidence \(String(format: "%.2f", result.averageConfidence)) · \(result.engine)")
                ocrProgress = (index + 1, targets.count)
            } catch {
                log(.error, "OCR", "Page \(pageNumber) failed: \(error.localizedDescription)")
                ocrProgress = (index + 1, targets.count)
            }
        }
    }

    private static func tesseractLanguage(from languages: [String]) -> String {
        guard let first = languages.first else { return "eng" }
        let code = first.split(separator: "-").first.map(String.init) ?? "eng"
        return code.isEmpty ? "eng" : code
    }

    // MARK: - Planning

    func generatePlan() async {
        guard let info = documentInfo, let url = documentURL else {
            present(error: EngineFailure(code: "no_document", message: "Import a PDF first.", details: nil))
            return
        }
        let trimmed = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            present(error: EngineFailure(code: "no_instruction",
                                         message: "Describe the change you want, for example: remove the text “UNSIGNED CORRECTED DRAFT”.",
                                         details: nil))
            return
        }
        guard !isPlanning else { return }
        guard connectionState.isConnected || aiModels.isEmpty else {
            present(error: EngineFailure(code: "offline",
                                         message: "The local oMLX server is not reachable. Check Settings → AI.",
                                         details: nil))
            return
        }

        isPlanning = true
        progressMessage = "Asking \(settings.ai.reasoningModel) for a modification plan"
        defer { isPlanning = false; progressMessage = nil }

        if info.needsOCR, ocrResults.isEmpty {
            await runOCR()
        }

        do {
            try await ensureJob(for: url)
            let client = OMLXClient(config: settings.ai, localOnly: settings.localOnlyNetworking)
            let planner = AIPlanner(client: client)
            let outcome = try await planner.generatePlan(
                instruction: trimmed,
                document: info,
                ocr: ocrResults,
                ocrAvailable: true)

            var repaired = outcome.plan
            if let job {
                try? await WorkspaceManager.shared.writePlan(repaired, to: job)
            }
            plan = repaired
            planIssues = outcome.issues
            enabledOperationIDs = Set(repaired.operations.map(\.id))
            planSource = outcome.rawResponse
            redoPlans = []
            aiTurns.insert(AITurn(date: Date(), instruction: trimmed,
                                  responseSummary: repaired.summary,
                                  rawResponse: outcome.rawResponse,
                                  model: outcome.model, duration: outcome.duration,
                                  usage: outcome.usage), at: 0)

            log(.success, "Plan",
                "\(repaired.operations.count) operation(s) proposed in \(String(format: "%.1f s", outcome.duration))\(outcome.attempts > 1 ? " (retried once)" : "")")
            for warning in repaired.warnings { log(.warning, "Plan", warning) }
            for issue in outcome.issues where issue.severity != .info {
                log(issue.severity == .error ? .error : .warning, "Validate", issue.message)
            }
            if let job {
                try? await WorkspaceManager.shared.writePlan(repaired, to: job)
            }
            _ = job
        } catch {
            log(.error, "Plan", error.localizedDescription)
            present(error: error)
        }
    }

    func toggleOperation(_ id: String) {
        if enabledOperationIDs.contains(id) {
            enabledOperationIDs.remove(id)
        } else {
            enabledOperationIDs.insert(id)
        }
    }

    var activePlan: ModificationPlan? {
        guard let plan else { return nil }
        let operations = plan.operations.filter { enabledOperationIDs.contains($0.id) }
        guard !operations.isEmpty else { return nil }
        return ModificationPlan(summary: plan.summary, operations: operations,
                                documentType: plan.documentType, warnings: plan.warnings,
                                requiresReview: plan.requiresReview)
    }

    // MARK: - Execution

    func applyPlan() async {
        guard let url = documentURL, let info = documentInfo else { return }
        guard !isExecuting else { return }

        let combined: ModificationPlan
        if let active = activePlan {
            combined = active
        } else if !appliedPlans.isEmpty {
            combined = ModificationPlan(summary: "Reapply previous changes",
                                        operations: appliedPlans.flatMap(\.operations))
        } else {
            present(error: EngineFailure(code: "no_plan",
                                         message: "Generate a plan or select at least one operation first.",
                                         details: nil))
            return
        }

        let blocking = ModificationPlanValidator.validate(combined, document: info, ocrAvailable: true)
            .filter { $0.severity == .error }
        guard blocking.isEmpty else {
            planIssues = ModificationPlanValidator.validate(combined, document: info, ocrAvailable: true)
            present(error: EngineFailure(code: "invalid_plan",
                                         message: "The plan has \(blocking.count) blocking issue(s). Fix them before applying.",
                                         details: blocking.map(\.message).joined(separator: "\n")))
            return
        }

        isExecuting = true
        progressMessage = "Applying approved operations"
        defer { isExecuting = false; progressMessage = nil }

        do {
            try await ensureJob(for: url)
            guard let job else { return }
            let result = try await PlanExecutionService.shared.execute(
                plan: combined,
                sourceURL: url,
                job: job,
                pythonExecutable: effectivePython,
                ocrLanguage: Self.tesseractLanguage(from: settings.ocrLanguages),
                imageQuality: settings.outputQuality)

            executionResult = result
            modifiedDocument = PDFDocument(url: result.outputURL)
            validationReport = result.verification
            comparisonMode = true
            lastExportURL = result.outputURL
            appliedPlans.append(combined)
            redoPlans = []

            for operation in result.operations {
                let level: LogLevel = operation.isWarning ? .warning : .success
                log(level, "Execute", "\(operation.type ?? "operation"): \(operation.message ?? operation.status ?? "")")
            }
            if let verification = result.verification {
                log(verification.status == "passed" ? .success : .warning, "Validate",
                    "Output validation \(verification.status) · \(verification.checks.count) checks")
                for check in verification.failures {
                    log(.error, "Validate", "\(check.name): \(check.detail)")
                }
            }
            log(.success, "Export",
                "Modified PDF ready: \(ByteCountFormatter.string(fromByteCount: Int64(result.outputSize), countStyle: .file)) in \(String(format: "%.1f s", result.duration))")
            if let comparison = result.comparison {
                log(.info, "Compare", comparison.summaryText)
            }
        } catch {
            log(.error, "Execute", error.localizedDescription)
            present(error: error)
        }
    }

    func undoLastChange() async {
        guard let last = appliedPlans.popLast() else { return }
        redoPlans.append(last)
        await reapplyHistory()
    }

    func redoLastChange() async {
        guard let plan = redoPlans.popLast() else { return }
        appliedPlans.append(plan)
        await reapplyHistory()
    }

    private func reapplyHistory() async {
        guard let url = documentURL, let info = documentInfo else { return }
        if appliedPlans.isEmpty {
            modifiedDocument = nil
            executionResult = nil
            validationReport = nil
            comparisonMode = false
            log(.info, "History", "Reverted to the original document preview")
            return
        }
        let combined = ModificationPlan(summary: "Reapplied history",
                                        operations: appliedPlans.flatMap(\.operations))
        let blocking = ModificationPlanValidator.validate(combined, document: info, ocrAvailable: true)
            .filter { $0.severity == .error }
        guard blocking.isEmpty else { return }
        isExecuting = true
        defer { isExecuting = false }
        do {
            try await ensureJob(for: url)
            guard let job else { return }
            let result = try await PlanExecutionService.shared.execute(
                plan: combined, sourceURL: url, job: job,
                pythonExecutable: effectivePython,
                ocrLanguage: Self.tesseractLanguage(from: settings.ocrLanguages),
                imageQuality: settings.outputQuality)
            executionResult = result
            modifiedDocument = PDFDocument(url: result.outputURL)
            validationReport = result.verification
            comparisonMode = true
        } catch {
            present(error: error)
        }
    }

    // MARK: - Explanation

    func explainPlan() async {
        guard let plan = activePlan else {
            present(error: EngineFailure(code: "no_plan", message: "Generate a plan first.", details: nil))
            return
        }
        guard !isExplaining else { return }
        isExplaining = true
        explainText = ""
        defer { isExplaining = false }
        do {
            let planner = AIPlanner(client: OMLXClient(config: settings.ai, localOnly: settings.localOnlyNetworking))
            _ = try await planner.explain(plan: plan, instruction: instruction) { [weak self] delta in
                Task { @MainActor in self?.explainText += delta }
            }
        } catch {
            log(.warning, "Explain", error.localizedDescription)
            explainText = "Explanation unavailable: \(error.localizedDescription)"
        }
    }

    // MARK: - Export

    func exportOutput() {
        guard let output = executionResult?.outputURL else {
            present(error: EngineFailure(code: "nothing_to_export",
                                         message: "Apply a plan before exporting.", details: nil))
            return
        }
        let panel = NSSavePanel()
        panel.title = "Export corrected PDF"
        panel.nameFieldStringValue = suggestedOutputName()
        panel.allowedContentTypes = [.pdf]
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let destination = panel.url {
            do {
                if FileManager.default.fileExists(atPath: destination.path) {
                    try FileManager.default.removeItem(at: destination)
                }
                try FileManager.default.copyItem(at: output, to: destination)
                lastExportURL = destination
                log(.success, "Export", "Saved to \(destination.path)")
                toastMessage = "Saved \(destination.lastPathComponent)"
            } catch {
                present(error: error)
            }
        }
    }

    func exportReport() {
        guard let executionResult, let info = documentInfo else { return }
        let panel = NSSavePanel()
        panel.title = "Export validation report"
        panel.nameFieldStringValue = "aaira-report-\(URL(fileURLWithPath: info.path).deletingPathExtension().lastPathComponent).json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        var report: [String: Any] = [
            "original": info.path,
            "original_sha256": info.sha256,
            "output": executionResult.outputURL.path,
            "output_sha256": executionResult.outputSHA256,
            "page_count": executionResult.pageCount,
            "operations": executionResult.operations.compactMap { operation in
                ["id": operation.id ?? "", "type": operation.type ?? "",
                 "status": operation.status ?? "", "message": operation.message ?? ""]
            },
            "validation": (executionResult.verification?.checks ?? []).map { check in
                ["name": check.name, "status": check.status, "detail": check.detail]
            },
            "warnings": executionResult.warnings,
            "duration_seconds": executionResult.duration,
            "generated_at": ISO8601DateFormatter().string(from: Date())
        ]
        if let comparison = executionResult.comparison {
            report["changed_pages"] = comparison.changedPages
        }
        do {
            let data = try JSONSerialization.data(withJSONObject: report,
                                                  options: [.prettyPrinted, .sortedKeys])
            try data.write(to: destination, options: .atomic)
            toastMessage = "Report saved"
        } catch {
            present(error: error)
        }
    }

    private func suggestedOutputName() -> String {
        let base = documentURL?.deletingPathExtension().lastPathComponent ?? "document"
        return "\(base)-corrected.pdf"
    }

    // MARK: - Cancellation & errors

    func cancelCurrentWork() {
        workTask?.cancel()
        Task { await ProcessRunner.shared.cancelAll() }
        isPlanning = false
        isExecuting = false
        isRunningOCR = false
        progressMessage = nil
        log(.warning, "App", "Cancelled the active operation")
    }

    func present(error: Error) {
        errorMessage = error.localizedDescription
        showError = true
    }

    // MARK: - Logging

    func log(_ level: LogLevel, _ category: String, _ message: String, duration: Double? = nil) {
        let entry = ProcessingLogEntry(date: Date(), level: level, category: category,
                                       message: message, duration: duration)
        logs.append(entry)
        if logs.count > 800 { logs.removeFirst(logs.count - 800) }
    }

    func exportDiagnostics() {
        let panel = NSSavePanel()
        panel.title = "Export sanitised diagnostics"
        panel.nameFieldStringValue = "aaira-diagnostics.txt"
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        var lines = ["Aaira PDF Studio diagnostics",
                     "Generated: \(Date())",
                     "Python: \(effectivePython)",
                     "Engine: \(PythonBridge.resolveEngineScript()?.path ?? "missing")",
                     "oMLX: \(settings.ai.baseURLString) · \(connectionState.label)",
                     ""]
        for entry in logs {
            lines.append("[\(entry.formattedTime)] [\(entry.level.rawValue)] [\(entry.category)] \(entry.message)")
        }
        try? lines.joined(separator: "\n").write(to: destination, atomically: true, encoding: .utf8)
        toastMessage = "Diagnostics exported"
    }

    func clearLogs() { logs.removeAll() }

    // MARK: - Recent documents

    private func loadRecentDocuments() {
        guard let data = UserDefaults.standard.data(forKey: "aaira.recentDocuments"),
              let decoded = try? JSONDecoder().decode([RecentDocument].self, from: data) else { return }
        recentDocuments = decoded
    }

    private func addRecent(url: URL, pageCount: Int) {
        recentDocuments.removeAll { $0.path == url.path }
        recentDocuments.insert(RecentDocument(path: url.path, lastOpened: Date(), pageCount: pageCount), at: 0)
        if recentDocuments.count > 12 { recentDocuments = Array(recentDocuments.prefix(12)) }
        if let data = try? JSONEncoder().encode(recentDocuments) {
            UserDefaults.standard.set(data, forKey: "aaira.recentDocuments")
        }
    }
}

extension ConnectionState {
    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}
