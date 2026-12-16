import AppKit
import Combine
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

enum ViewerMode: String, CaseIterable, Identifiable {
    case original
    case modified
    case compare
    case diff

    var id: String { rawValue }

    var label: String {
        switch self {
        case .original: return "Original"
        case .modified: return "Modified"
        case .compare: return "Compare"
        case .diff: return "Diff"
        }
    }
}

struct RecentDocument: Codable, Identifiable, Hashable {
    var id: String { path }
    let path: String
    let lastOpened: Date
    let pageCount: Int
}

struct PlanFocusRequest: Equatable {
    let id = UUID()
    let page: Int
    let rect: CGRect?
    let isTopLeftSpace: Bool
}

@MainActor
final class AppState: ObservableObject {
    // MARK: - Published state
    @Published var openDocuments: [URL] = []
    @Published var documentURL: URL?
    @Published var document: PDFDocument?
    @Published var documentInfo: PDFDocumentInfo?
    @Published var inspectionWarnings: [String] = []
    @Published var ocrResults: [Int: OCRPageResult] = [:]
    @Published var instruction: String = ""
    @Published var plan: ModificationPlan?
    @Published var planIssues: [PlanIssue] = []
    @Published var enabledOperationIDs: Set<String> = []
    @Published var lastPlanInstruction: String = ""
    @Published var attachPageImages = true
    @Published var selectedOperationID: String?
    private var lastPlanUsedCalcTool = false
    @Published var planHighlights: [PDFTargetHighlight] = []
    @Published var showPlanHighlights = true
    @Published var focusRequest: PlanFocusRequest?
    @Published var aiModels: [AIModel] = []
    @Published var connectionState: ConnectionState = .unknown
    @Published var logs: [ProcessingLogEntry] = []
    @Published var aiTurns: [AITurn] = []
    @Published var executionResult: ExecutionResult?
    @Published var modifiedDocument: PDFDocument?
    @Published var validationReport: ValidationReport?
    @Published var viewerMode: ViewerMode = .original
    @Published var currentPage = 1
    @Published var recentDocuments: [RecentDocument] = []
    @Published var explainText = ""
    @Published var isExplaining = false
    @Published var analysisText = ""
    @Published var isAnalyzing = false
    @Published var lastExportURL: URL?
    @Published var planSource: String = ""
    @Published var showLogs = false
    @Published var showPlanDetails = false
    @Published var memoryUsageMB: Double = 0

    @Published var requiresApplyConfirmation = false
    @Published var applyConfirmationMessage = ""

    @Published var isImporting = false
    @Published var isInspecting = false
    @Published var isRunningOCR = false
    @Published var isPlanning = false
    @Published var isExecuting = false
    @Published var isExporting = false
    @Published var isValidating = false
    @Published var progressMessage: String?
    @Published var ocrProgress: (done: Int, total: Int)?

    @Published var errorMessage: String?
    @Published var showError = false
    @Published var toastMessage: String?
    @Published var lastFailedURL: URL?

    // History for undo / redo (deterministic re-execution from the original)
    @Published private(set) var appliedPlans: [ModificationPlan] = []
    private var redoPlans: [ModificationPlan] = []

    // MARK: - Collaborators
    let settingsStore: SettingsStore
    let dependencies = DependencyManager()
    private let ocrService = OCRService()
    private var workTask: Task<Void, Never>?
    private var job: WorkspaceJob?
    private var cancellables: Set<AnyCancellable> = []
    private var didAutoSelectVision = false

    var settings: AppSettings {
        get { settingsStore.settings }
        set {
            settingsStore.settings = newValue
            syncRuntimeSettings()
        }
    }

    var comparisonMode: Bool {
        get { viewerMode == .compare }
        set {
            if newValue, modifiedDocument != nil {
                viewerMode = .compare
            } else {
                viewerMode = modifiedDocument != nil ? .modified : .original
            }
        }
    }

    var isBusy: Bool {
        isImporting || isInspecting || isRunningOCR || isPlanning || isExecuting || isAnalyzing || isValidating
    }

    var canUndo: Bool { !appliedPlans.isEmpty && !isBusy }
    var canRedo: Bool { !redoPlans.isEmpty && !isBusy }
    var hasModifications: Bool { executionResult != nil }
    var canExport: Bool { executionResult != nil && validationReport?.failed != true }

    var effectivePython: String {
        PythonBridge.resolvePythonExecutable(
            preferred: settings.pythonExecutable,
            virtualEnv: settings.pythonVirtualEnv
        )
    }

    var selectedModel: String { settings.ai.reasoningModel }
    var selectedVisionModel: String { settings.ai.visionModel }
    var currentJobDirectory: URL? { job?.directory }
    var currentOutputURL: URL? { executionResult?.outputURL }

    init(settingsStore: SettingsStore? = nil) {
        self.settingsStore = settingsStore ?? SettingsStore()
        self.settingsStore.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        self.dependencies.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        AppLogger.storeDocumentText = self.settingsStore.settings.storeDocumentTextInLogs
        loadRecentDocuments()
        refreshMemoryUsage()
        log(.info, "App", "Aaira PDF Studio ready · engine: \(effectivePython)")
    }

    func syncRuntimeSettings() {
        let current = settingsStore.settings
        AppLogger.storeDocumentText = current.storeDocumentTextInLogs
        Task {
            await WorkspaceManager.shared.configure(workingDirectory: current.workingDirectory)
            await ProcessRunner.shared.setMaxConcurrent(current.maxConcurrentTasks)
        }
    }

    func refreshMemoryUsage() {
        memoryUsageMB = WorkspaceManager.currentMemoryMB()
    }

    // MARK: - Task wrappers (ensuring cancellation tracks UI-triggered work)

    private func launchTrackedWork(_ work: @escaping @MainActor () async -> Void) {
        workTask?.cancel()
        workTask = Task { await work() }
    }

    func startGeneratePlan() { launchTrackedWork { await self.generatePlan() } }
    func startFixExecutionIssuesWithAI() { launchTrackedWork { await self.fixExecutionIssuesWithAI() } }
    func startApplyPlan() { launchTrackedWork { await self.applyPlan() } }
    func startOCR(pages: [Int]? = nil, forceRefresh: Bool = false) {
        launchTrackedWork { await self.runOCR(pages: pages, forceRefresh: forceRefresh) }
    }
    func startAnalyzeDocument() { launchTrackedWork { await self.analyzeDocument() } }
    func startExplainPlan() { launchTrackedWork { await self.explainPlan() } }
    func startReinspect() { launchTrackedWork { await self.retryInspection() } }
    func startRetryValidation() { launchTrackedWork { await self.retryValidation() } }
    func startUndo() { launchTrackedWork { await self.undoLastChange() } }
    func startRedo() { launchTrackedWork { await self.redoLastChange() } }

    func requestApplyPlan() {
        guard let info = documentInfo, let active = activePlan else {
            startApplyPlan()
            return
        }
        let hasMutating = active.operations.contains { OperationCatalog.definition(for: $0.type)?.mutating == true }
        var reasons: [String] = []
        let lowConfidence = active.operations
            .flatMap { ModificationPlanValidator.targetPages($0, pageCount: info.pageCount) }
            .filter { page in
                guard let pageInfo = info.pages.first(where: { $0.number == page }),
                      !pageInfo.hasText,
                      let ocr = ocrResults[page] else { return false }
                return ocr.isLowConfidence
            }
        let uniqueLow = Array(Set(lowConfidence)).sorted()
        if hasMutating && (info.signatures.signed || info.signatures.hasSignatureFields) {
            reasons.append("This document has cryptographic signature(s). Applying mutating edits writes an unsigned modified copy and invalidates the digital signature(s); the original signed PDF remains untouched.")
        }
        if hasMutating && info.signatures.hasVisualAuthorizationMarks {
            reasons.append("Visual authorization marks or stamps were detected. Materially altered documents require fresh authorisation rather than relying on prior stamps/signatures.")
        }
        if hasMutating && !uniqueLow.isEmpty {
            let list = uniqueLow.map(String.init).joined(separator: ", ")
            reasons.append("Scanned page(s) \(list) have low OCR confidence. Double-check the targets before writing output.")
        }
        if reasons.isEmpty {
            startApplyPlan()
        } else {
            applyConfirmationMessage = reasons.joined(separator: "\n\n")
            requiresApplyConfirmation = true
        }
    }

    func confirmApplyPlan() {
        requiresApplyConfirmation = false
        applyConfirmationMessage = ""
        startApplyPlan()
    }

    // MARK: - Bootstrap

    func bootstrap() async {
        await WorkspaceManager.shared.configure(workingDirectory: settings.workingDirectory)
        await ProcessRunner.shared.setMaxConcurrent(settings.maxConcurrentTasks)
        await dependencies.refresh(
            pythonPreference: settings.pythonExecutable.isEmpty ? nil : settings.pythonExecutable,
            virtualEnvPreference: settings.pythonVirtualEnv.isEmpty ? nil : settings.pythonVirtualEnv
        )
        await refreshModels()
        if settings.tempRetentionDays > 0 {
            let removed = (try? await WorkspaceManager.shared.cleanupOlderThan(days: settings.tempRetentionDays)) ?? 0
            if removed > 0 { log(.debug, "Workspace", "Removed \(removed) expired job/cache file(s)") }
        }
        refreshMemoryUsage()
    }

    func refreshModels() async {
        connectionState = .connecting
        let client = OMLXClient(config: settings.ai, localOnly: settings.localOnlyNetworking)
        do {
            let report = try await client.healthCheck()
            aiModels = report.models
            connectionState = .connected(models: report.modelCount, latency: report.latency)
            log(.success, "oMLX", "Connected to \(settings.ai.baseURLString) · \(report.modelCount) models")

            let ids = Set(report.models.map(\.id))
            if settings.ai.reasoningModel.isEmpty || !ids.contains(settings.ai.reasoningModel) {
                if let first = report.models.first(where: { !$0.isVisionCapable }) ?? report.models.first {
                    settingsStore.update { $0.ai.reasoningModel = first.id }
                }
            }
            if !didAutoSelectVision {
                didAutoSelectVision = true
                if settings.ocrVerificationModel.isEmpty || !ids.contains(settings.ocrVerificationModel) {
                    if let paddle = report.models.first(where: { $0.id.lowercased().contains("paddleocr") }) {
                        settingsStore.update { $0.ocrVerificationModel = paddle.id }
                    } else if let glm = report.models.first(where: { $0.id.lowercased().contains("glm-ocr") }) {
                        settingsStore.update { $0.ocrVerificationModel = glm.id }
                    }
                }
                if settings.ai.visionModel.isEmpty {
                    let reasoning = report.models.first { $0.id == settings.ai.reasoningModel }
                    if let preferred = (reasoning?.isVisionCapable == true ? reasoning : nil)
                        ?? report.models.first(where: \.isVisionCapable) {
                        settingsStore.update { $0.ai.visionModel = preferred.id }
                    }
                }
            }
        } catch is CancellationError {
            connectionState = .unknown
        } catch {
            connectionState = .failed(error.localizedDescription)
            log(.warning, "oMLX", "Connection failed: \(error.localizedDescription)")
        }
    }

    func updateAIConfig(_ mutate: (inout AIConfig) -> Void) {
        settingsStore.update { mutate(&$0.ai) }
    }

    func setVisionModel(_ id: String) {
        didAutoSelectVision = true
        settingsStore.update { $0.ai.visionModel = id }
    }

    // MARK: - Document import & multi-document switcher

    func importDocument(url: URL) {
        let standardized = url.standardizedFileURL
        guard !isInspecting, !isRunningOCR else {
            log(.warning, "Import", "A document operation is already running")
            return
        }
        launchTrackedWork { await self.openDocument(url: standardized, bypassCache: false) }
    }

    func switchDocument(to url: URL) {
        guard url.standardizedFileURL != documentURL?.standardizedFileURL else { return }
        importDocument(url: url)
    }

    func presentOpenPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.title = "Open PDFs"
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        for url in panel.urls {
            let std = url.standardizedFileURL
            if !openDocuments.contains(std) { openDocuments.append(std) }
        }
        importDocument(url: panel.urls[0])
    }

    func openDocument(url: URL, bypassCache: Bool = false) async {
        let standardized = url.standardizedFileURL
        isImporting = true
        lastFailedURL = nil
        progressMessage = "Importing \(standardized.lastPathComponent)"
        defer { isImporting = false; progressMessage = nil; refreshMemoryUsage() }

        await WorkspaceManager.shared.configure(workingDirectory: settings.workingDirectory)
        resetDocumentState()
        documentURL = standardized
        if !openDocuments.contains(standardized) {
            openDocuments.append(standardized)
        }
        log(.info, "Import", "Opening \(standardized.lastPathComponent)")

        guard let pdf = PDFDocument(url: standardized) else {
            lastFailedURL = standardized
            present(error: EngineFailure(code: "unreadable_pdf",
                                         message: "This file could not be opened as a PDF.",
                                         details: standardized.lastPathComponent))
            documentURL = nil
            return
        }
        document = pdf
        isInspecting = true
        do {
            let outcome = try await PDFInspectionService.shared.inspect(
                url: standardized,
                pythonExecutable: effectivePython,
                maxSizeMB: settings.maxPDFSizeMB,
                maxPages: settings.maxPageCount,
                bypassCache: bypassCache
            )
            documentInfo = outcome.info
            inspectionWarnings = outcome.warnings
            isInspecting = false
            let cacheSuffix = outcome.fromCache ? " (cached)" : ""
            log(.success, "Inspect",
                "\(outcome.info.pageCount) pages · \(outcome.info.classificationLabel) · \(outcome.info.fileSizeLabel) · \(String(format: "%.0f ms", outcome.duration * 1000))\(cacheSuffix)")
            for warning in outcome.warnings { log(.warning, "Inspect", warning) }
            if settings.recordHistory {
                addRecent(url: standardized, pageCount: outcome.info.pageCount)
            }

            try? await ensureJob(for: standardized)

            if outcome.info.needsOCR {
                let engineLabel = settings.preferredOCREngine == "tesseract"
                    ? "Tesseract"
                    : (settings.preferredOCREngine == "hybrid" ? "Hybrid (Apple Vision + oMLX OCR)" : "Apple Vision")
                log(.info, "OCR", "Document contains scanned pages; running \(engineLabel) OCR")
                await runOCR()
            }
        } catch is CancellationError {
            isInspecting = false
        } catch {
            isInspecting = false
            lastFailedURL = standardized
            present(error: error)
            log(.error, "Inspect", error.localizedDescription)
            document = nil
            documentInfo = nil
            documentURL = nil
        }
    }

    func retryInspection() async {
        guard let target = documentURL ?? lastFailedURL else { return }
        await openDocument(url: target, bypassCache: true)
    }

    private func ensureJob(for url: URL) async throws {
        if job == nil || job?.sourceURL != url {
            await WorkspaceManager.shared.configure(workingDirectory: settings.workingDirectory)
            job = try await WorkspaceManager.shared.createJob(sourceURL: url)
            log(.debug, "Workspace", "Job workspace: \(job?.directory.lastPathComponent ?? "-")")
        }
    }

    func closeDocument(_ url: URL? = nil) {
        let target = (url ?? documentURL)?.standardizedFileURL
        if let target {
            openDocuments.removeAll { $0 == target }
        }
        if target == documentURL?.standardizedFileURL || url == nil {
            workTask?.cancel()
            resetDocumentState()
            if let next = openDocuments.first {
                importDocument(url: next)
            }
        }
    }

    private func resetDocumentState() {
        documentInfo = nil
        document = nil
        documentURL = nil
        ocrResults = [:]
        plan = nil
        planIssues = []
        enabledOperationIDs = []
        lastPlanInstruction = ""
        lastPlanUsedCalcTool = false
        selectedOperationID = nil
        planHighlights = []
        focusRequest = nil
        executionResult = nil
        modifiedDocument = nil
        validationReport = nil
        viewerMode = .original
        explainText = ""
        analysisText = ""
        appliedPlans = []
        redoPlans = []
        currentPage = 1
        job = nil
        inspectionWarnings = []
    }

    // MARK: - OCR

    func runOCR(pages: [Int]? = nil, forceRefresh: Bool = false) async {
        guard let document, let info = documentInfo, let url = documentURL else { return }
        guard !isRunningOCR else { return }
        isRunningOCR = true
        defer { isRunningOCR = false; ocrProgress = nil; progressMessage = nil; refreshPlanHighlights(); refreshMemoryUsage() }

        let targets = pages ?? info.pages.filter { $0.classification == "scanned" || $0.classification == "hybrid" }.map(\.number)
        guard !targets.isEmpty else {
            log(.info, "OCR", "No scanned pages to recognise")
            return
        }

        let rawPref = settings.preferredOCREngine.lowercased()
        let preferred = rawPref == "tesseract" ? "tesseract" : (rawPref == "hybrid" ? "hybrid" : "vision")
        let resolvedOMLXOCRModel: String = {
            guard preferred == "hybrid" else { return "" }
            let configured = settings.ocrVerificationModel.trimmingCharacters(in: .whitespacesAndNewlines)
            if !configured.isEmpty { return configured }
            if let paddle = aiModels.first(where: { $0.id.lowercased().contains("paddleocr") }) {
                return paddle.id
            }
            if let glm = aiModels.first(where: { $0.id.lowercased().contains("glm-ocr") }) {
                return glm.id
            }
            return ""
        }()
        let tessLang = Self.tesseractLanguage(from: settings.ocrLanguages)
        let visionLangKey = settings.ocrLanguages.joined(separator: "+")
        let prep = settings.ocrPreprocess
        let dpi = max(72, settings.ocrDPI)

        ocrProgress = (0, targets.count)
        let engineLabel = preferred == "tesseract"
            ? "Tesseract"
            : (preferred == "hybrid" && !resolvedOMLXOCRModel.isEmpty ? "Hybrid (Apple Vision + \(resolvedOMLXOCRModel))" : "Apple Vision")
        log(.info, "OCR", "Starting \(engineLabel) OCR on \(targets.count) page(s) at \(dpi) DPI")

        var pagesToRefine: [Int] = []
        let langKey = preferred == "tesseract"
            ? tessLang
            : (resolvedOMLXOCRModel.isEmpty ? visionLangKey : "\(visionLangKey)+\(resolvedOMLXOCRModel)")

        // Phase 1: Run Apple Vision (or Tesseract) strictly sequentially across all pages first.
        for (index, pageNumber) in targets.enumerated() {
            if Task.isCancelled { break }
            guard let page = document.page(at: pageNumber - 1) else { continue }
            progressMessage = "OCR page \(pageNumber) of \(targets.count)"

            if !forceRefresh,
               let cached = await WorkspaceManager.shared.cachedOCR(
                sha256: info.sha256,
                page: pageNumber,
                engine: preferred,
                dpi: dpi,
                languageKey: langKey,
                preprocessKey: prep.cacheKey
               ) {
                ocrResults[pageNumber] = cached
                log(.debug, "OCR", "Page \(pageNumber) loaded from cache (\(cached.engineDisplayName), conf \(String(format: "%.2f", cached.averageConfidence)))")
                ocrProgress = (index + 1, targets.count)
                continue
            }

            do {
                let result: OCRPageResult
                if preferred == "tesseract" {
                    result = try await runTesseractFirst(
                        page: page, pageNumber: pageNumber, url: url,
                        tessLang: tessLang, dpi: dpi, prep: prep
                    )
                } else {
                    result = try await runVisionFirst(
                        page: page, pageNumber: pageNumber, url: url,
                        tessLang: tessLang, dpi: dpi, prep: prep
                    )
                    if preferred == "hybrid" && !resolvedOMLXOCRModel.isEmpty {
                        pagesToRefine.append(pageNumber)
                    }
                }
                ocrResults[pageNumber] = result
                if !pagesToRefine.contains(pageNumber) {
                    await WorkspaceManager.shared.saveOCR(
                        result,
                        sha256: info.sha256,
                        engine: preferred,
                        dpi: dpi,
                        languageKey: langKey,
                        preprocessKey: prep.cacheKey
                    )
                    log(.success, "OCR",
                        "Page \(pageNumber): \(result.lines.count) lines · confidence \(String(format: "%.2f", result.averageConfidence)) · \(result.engineDisplayName)")
                }
            } catch is CancellationError {
                break
            } catch {
                log(.error, "OCR", "Page \(pageNumber) failed: \(error.localizedDescription)")
            }
            ocrProgress = (index + 1, targets.count)
        }

        // Phase 2: Only after Apple Vision finishes, run oMLX OCR verification sequentially (one model at a time).
        if preferred == "hybrid", !resolvedOMLXOCRModel.isEmpty, !pagesToRefine.isEmpty {
            let omlxClient = OMLXClient(config: settings.ai, localOnly: settings.localOnlyNetworking)
            for pageNumber in pagesToRefine {
                if Task.isCancelled { break }
                guard let page = document.page(at: pageNumber - 1),
                      let baseResult = ocrResults[pageNumber] else { continue }
                progressMessage = "Verifying page \(pageNumber) numbers with \(resolvedOMLXOCRModel)…"
                let refined = await ocrService.refineWithOMLX(
                    result: baseResult,
                    page: page,
                    dpi: CGFloat(dpi),
                    preprocessOptions: prep,
                    maxMegapixels: settings.maxImageMegapixels,
                    model: resolvedOMLXOCRModel,
                    client: omlxClient
                )
                ocrResults[pageNumber] = refined.result
                await WorkspaceManager.shared.saveOCR(
                    refined.result,
                    sha256: info.sha256,
                    engine: preferred,
                    dpi: dpi,
                    languageKey: langKey,
                    preprocessKey: prep.cacheKey
                )
                if refined.refinedCount > 0 {
                    log(.info, "OCR", "Page \(pageNumber): \(resolvedOMLXOCRModel) verified/corrected \(refined.refinedCount) numeric line(s)")
                }
                log(.success, "OCR",
                    "Page \(pageNumber): \(refined.result.lines.count) lines · confidence \(String(format: "%.2f", refined.result.averageConfidence)) · \(refined.result.engineDisplayName)")
            }
        }
    }

    private func runVisionFirst(page: PDFPage,
                                pageNumber: Int,
                                url: URL,
                                tessLang: String,
                                dpi: Int,
                                prep: OCRPreprocessOptions) async throws -> OCRPageResult {
        do {
            let primary = try await ocrService.recognize(
                page: page,
                pageNumber: pageNumber,
                languages: settings.ocrLanguages,
                dpi: CGFloat(dpi),
                preprocessOptions: prep,
                maxMegapixels: settings.maxImageMegapixels
            )
            if primary.isLowConfidence {
                log(.warning, "OCR", "Page \(pageNumber) Vision confidence \(String(format: "%.2f", primary.averageConfidence)); trying Tesseract fallback")
                if let fallback = try? await ocrService.recognizeWithTesseract(
                    pdfPath: url.path,
                    pageNumber: pageNumber,
                    pythonExecutable: effectivePython,
                    language: tessLang,
                    dpi: dpi,
                    preprocessOptions: prep
                ), fallback.averageConfidence >= primary.averageConfidence {
                    return fallback
                }
            }
            return primary
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            log(.warning, "OCR", "Page \(pageNumber) Vision failed; trying Tesseract fallback")
            return try await ocrService.recognizeWithTesseract(
                pdfPath: url.path,
                pageNumber: pageNumber,
                pythonExecutable: effectivePython,
                language: tessLang,
                dpi: dpi,
                preprocessOptions: prep
            )
        }
    }

    private func runTesseractFirst(page: PDFPage,
                                   pageNumber: Int,
                                   url: URL,
                                   tessLang: String,
                                   dpi: Int,
                                   prep: OCRPreprocessOptions) async throws -> OCRPageResult {
        do {
            let primary = try await ocrService.recognizeWithTesseract(
                pdfPath: url.path,
                pageNumber: pageNumber,
                pythonExecutable: effectivePython,
                language: tessLang,
                dpi: dpi,
                preprocessOptions: prep
            )
            if primary.isLowConfidence {
                log(.warning, "OCR", "Page \(pageNumber) Tesseract confidence \(String(format: "%.2f", primary.averageConfidence)); trying Apple Vision fallback")
                if let fallback = try? await ocrService.recognize(
                    page: page,
                    pageNumber: pageNumber,
                    languages: settings.ocrLanguages,
                    dpi: CGFloat(dpi),
                    preprocessOptions: prep,
                    maxMegapixels: settings.maxImageMegapixels
                ), fallback.averageConfidence >= primary.averageConfidence {
                    return fallback
                }
            }
            return primary
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            log(.warning, "OCR", "Page \(pageNumber) Tesseract failed; trying Apple Vision fallback")
            return try await ocrService.recognize(
                page: page,
                pageNumber: pageNumber,
                languages: settings.ocrLanguages,
                dpi: CGFloat(dpi),
                preprocessOptions: prep,
                maxMegapixels: settings.maxImageMegapixels
            )
        }
    }

    /// Maps BCP-47 language tags (e.g. `en-US`, `hi-IN`, `gu-IN`) to Tesseract
    /// 3-letter ISO 639-2/T language codes joined with `+`.
    nonisolated static func tesseractLanguage(from languages: [String]) -> String {
        let map: [String: String] = [
            "en": "eng", "hi": "hin", "gu": "guj", "mr": "mar",
            "ta": "tam", "te": "tel", "bn": "ben", "pa": "pan",
            "kn": "kan", "ml": "mal", "ur": "urd", "fr": "fra",
            "de": "deu", "es": "spa", "it": "ita", "pt": "por",
            "nl": "nld", "ru": "rus", "ja": "jpn", "ko": "kor",
            "ar": "ara"
        ]
        var codes: [String] = []
        for raw in languages {
            let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }
            let parts = cleaned.replacingOccurrences(of: "_", with: "-").split(separator: "-")
            guard let first = parts.first?.lowercased() else { continue }
            let mapped: String
            if first == "zh" {
                let upper = cleaned.uppercased()
                mapped = (upper.contains("HANT") || upper.contains("-TW") || upper.contains("-HK"))
                    ? "chi_tra" : "chi_sim"
            } else if let found = map[first] {
                mapped = found
            } else if first.count == 3 {
                mapped = first
            } else {
                continue
            }
            if !codes.contains(mapped) { codes.append(mapped) }
        }
        return codes.isEmpty ? "eng" : codes.joined(separator: "+")
    }

    // MARK: - Planning & analysis

    func generatePlan() async {
        await runPlanGeneration(promptInstruction: instruction, displayInstruction: instruction)
    }

    func fixExecutionIssuesWithAI() async {
        guard let result = executionResult else { return }
        let report = validationReport ?? result.verification
        var problems: [String] = []
        for op in result.operations where op.isWarning || op.status == "error" {
            problems.append("- Operation [\(op.id ?? op.type ?? "op")] (\(op.type ?? "")): \(op.message ?? op.status ?? "warning")")
        }
        if let report {
            for check in report.failures {
                problems.append("- Validation failed (\(check.name)): \(check.detail)")
            }
            for check in report.warnings {
                problems.append("- Validation warning (\(check.name)): \(check.detail)")
            }
        }
        guard !problems.isEmpty else { return }

        let baseInstruction = (lastPlanInstruction.isEmpty ? instruction : lastPlanInstruction)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let repairPrompt = """
        \(baseInstruction)

        IMPORTANT — The previous plan ran against the PDF and produced these execution/validation issues that MUST be fixed:
        \(problems.joined(separator: "\n"))

        Inspect the failing pages with `read_page` / `search_document`, use `replace_text` with exact cell `bbox` (avoid guessing `add_text` boxes), and generate a corrected complete plan.
        """
        await runPlanGeneration(promptInstruction: repairPrompt, displayInstruction: "Fix validation issues: \(baseInstruction)")
    }

    private func runPlanGeneration(promptInstruction: String, displayInstruction: String) async {
        guard let info = documentInfo, let url = documentURL else {
            present(error: EngineFailure(code: "no_document", message: "Import a PDF first.", details: nil))
            return
        }
        let trimmed = promptInstruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            present(error: EngineFailure(code: "no_instruction",
                                         message: "Describe the change you want, for example: remove the text “DRAFT”.",
                                         details: nil))
            return
        }
        guard !isPlanning else { return }

        if case .unknown = connectionState {
            await refreshModels()
        }
        if !connectionState.isConnected {
            present(error: EngineFailure(code: "offline",
                                         message: "The local oMLX server is not reachable. Check Settings → AI and verify the server is running.",
                                         details: nil))
            return
        }

        isPlanning = true
        let modelLabel = settings.ai.reasoningModel.isEmpty ? "oMLX" : settings.ai.reasoningModel
        progressMessage = "Asking \(modelLabel) for a modification plan"
        defer { isPlanning = false; progressMessage = nil; refreshMemoryUsage() }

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
                ocrAvailable: true,
                sourceURL: url,
                pythonExecutable: effectivePython,
                ocrLanguage: Self.tesseractLanguage(from: settings.ocrLanguages),
                attachAllScannedImages: attachPageImages,
                maxImageMegapixels: settings.maxImageMegapixels,
                contextLength: reportedContextLength(for: settings.ai.reasoningModel),
                visionContextLength: reportedContextLength(for: settings.ai.visionModel),
                onStatus: { [weak self] status in
                    Task { @MainActor in
                        self?.progressMessage = status
                    }
                }
            )

            let proposed = outcome.plan
            // Double-validate against Python's strict schema validator as well.
            let engineIssues = await PDFValidationService.shared.validatePlan(
                proposed,
                pageCount: info.pageCount,
                allowUserPaths: false,
                pythonExecutable: effectivePython
            )
            var mergedIssues = outcome.issues
            let existingMessages = Set(mergedIssues.map(\.message))
            for issue in engineIssues where !existingMessages.contains(issue.message) {
                mergedIssues.append(issue)
            }

            if let job {
                try? await WorkspaceManager.shared.writePlan(proposed, to: job)
            }
            plan = proposed
            planIssues = mergedIssues
            enabledOperationIDs = Set(proposed.operations.map(\.id))
            lastPlanInstruction = displayInstruction.trimmingCharacters(in: .whitespacesAndNewlines)
            lastPlanUsedCalcTool = outcome.usedDeterministicCalculation
            selectedOperationID = nil
            planSource = outcome.rawResponse
            redoPlans = []
            refreshPlanHighlights()

            if settings.recordHistory {
                aiTurns.insert(AITurn(
                    date: Date(),
                    instruction: trimmed,
                    responseSummary: proposed.summary,
                    rawResponse: outcome.rawResponse,
                    model: outcome.model,
                    duration: outcome.duration,
                    usage: outcome.usage
                ), at: 0)
            }

            // Emit individual advisories first so the bottom footer ticker stays pinned to the crisp outcome line.
            for limitation in proposed.limitations { log(.info, "Plan", "Limitation: \(limitation)") }
            for warning in proposed.warnings { log(.warning, "Plan", warning) }
            for note in proposed.notes { log(.info, "Plan", note) }
            for issue in mergedIssues where issue.severity != .info {
                log(issue.severity == .error ? .error : .warning, "Validate", issue.message)
            }
            let warningCount = proposed.warnings.count + mergedIssues.filter { $0.severity == .warning }.count
            let errorCount = mergedIssues.filter { $0.severity == .error }.count
            let stepLabel: String? = if outcome.usedAgentLoop && outcome.toolSteps > 0 {
                outcome.toolSteps == 1 ? "1 tool step" : "\(outcome.toolSteps) tool steps"
            } else if outcome.attempts > 1 {
                outcome.attempts == 2 ? "retried once" : "retried \(outcome.attempts - 1) times"
            } else {
                nil
            }
            let suffix = [
                stepLabel,
                outcome.usedDeterministicCalculation ? "verified math" : nil,
                outcome.usedVisionModel ? "vision-assisted" : nil,
                errorCount > 0 ? "\(errorCount) error(s)" : nil,
                warningCount > 0 ? "\(warningCount) warning(s)" : nil
            ].compactMap { $0 }.joined(separator: ", ")
            log(.success, "Plan",
                "\(proposed.operations.count) operation(s) proposed in \(String(format: "%.1f s", outcome.duration))\(suffix.isEmpty ? "" : " (\(suffix))")")
        } catch is CancellationError {
            // Cancelled intentionally by user.
        } catch {
            log(.error, "Plan", error.localizedDescription)
            if let failure = error as? EngineFailure, let details = failure.details, !details.isEmpty {
                log(.warning, "Plan", "Details: \(details)", containsDocumentText: true)
            }
            present(error: error)
        }
    }

    func analyzeDocument() async {
        guard let info = documentInfo else {
            present(error: EngineFailure(code: "no_document", message: "Import a PDF first.", details: nil))
            return
        }
        guard !isAnalyzing else { return }
        if case .unknown = connectionState { await refreshModels() }
        guard connectionState.isConnected else {
            present(error: EngineFailure(code: "offline",
                                         message: "The local oMLX server is not reachable. Check Settings → AI.",
                                         details: nil))
            return
        }

        isAnalyzing = true
        analysisText = ""
        progressMessage = "Analyzing \(URL(fileURLWithPath: info.path).lastPathComponent)"
        defer { isAnalyzing = false; progressMessage = nil }

        if info.needsOCR, ocrResults.isEmpty {
            await runOCR()
        }

        do {
            let planner = AIPlanner(client: OMLXClient(config: settings.ai, localOnly: settings.localOnlyNetworking))
            let result = try await planner.analyzeDocument(
                document: info,
                ocr: ocrResults,
                contextLength: reportedContextLength(for: settings.ai.reasoningModel)
            ) { [weak self] delta in
                Task { @MainActor in self?.analysisText += delta }
            }
            log(.success, "Analyze", "Document summary generated in \(String(format: "%.1f s", result.duration))")
        } catch is CancellationError {
            // Cancelled intentionally.
        } catch {
            log(.warning, "Analyze", error.localizedDescription)
            analysisText = "Analysis unavailable: \(error.localizedDescription)"
        }
    }

    func toggleOperation(_ id: String) {
        if enabledOperationIDs.contains(id) {
            enabledOperationIDs.remove(id)
        } else {
            enabledOperationIDs.insert(id)
        }
        refreshPlanHighlights()
    }

    func setAllOperationsEnabled(_ enabled: Bool) {
        guard let plan else { return }
        enabledOperationIDs = enabled ? Set(plan.operations.map(\.id)) : []
        refreshPlanHighlights()
    }

    func updateOperation(_ updated: PlanOperation) {
        guard var current = plan,
              let index = current.operations.firstIndex(where: { $0.id == updated.id }) else { return }
        current.operations[index] = updated
        plan = current
        revalidateCurrentPlan()
        refreshPlanHighlights()
        if let job {
            Task { try? await WorkspaceManager.shared.writePlan(current, to: job) }
        }
    }

    func focusOperation(_ operation: PlanOperation) {
        selectedOperationID = operation.id
        if let firstHighlight = planHighlights.first(where: { $0.operationID == operation.id }) {
            currentPage = firstHighlight.page
            focusRequest = PlanFocusRequest(
                page: firstHighlight.page,
                rect: firstHighlight.rect,
                isTopLeftSpace: firstHighlight.isTopLeftSpace
            )
            return
        }
        if let page = ModificationPlanValidator.targetPages(
            operation,
            pageCount: documentInfo?.pageCount ?? 1
        ).first {
            currentPage = page
            focusRequest = PlanFocusRequest(page: page, rect: nil, isTopLeftSpace: true)
        }
    }

    func revalidateCurrentPlan() {
        guard let plan, let info = documentInfo else {
            planIssues = []
            return
        }
        let allowUserPaths = plan.operations.contains { $0.type == "merge_documents" }
        planIssues = ModificationPlanValidator.validate(
            plan,
            document: info,
            ocrAvailable: true,
            ocr: ocrResults,
            allowUserPaths: allowUserPaths,
            instruction: lastPlanInstruction,
            alreadyCalculated: lastPlanUsedCalcTool
        )
    }

    func refreshPlanHighlights() {
        guard let plan else {
            planHighlights = []
            return
        }
        let count = documentInfo?.pageCount ?? document?.pageCount ?? 1
        planHighlights = PlanHighlightResolver.resolve(
            plan: plan,
            enabledIDs: enabledOperationIDs,
            pageCount: count,
            ocr: ocrResults,
            document: document
        )
    }

    var activePlan: ModificationPlan? {
        guard let plan else { return nil }
        let operations = plan.operations.filter { enabledOperationIDs.contains($0.id) }
        guard !operations.isEmpty else { return nil }
        return ModificationPlan(
            summary: plan.summary,
            operations: operations,
            documentType: plan.documentType,
            warnings: plan.warnings,
            limitations: plan.limitations,
            notes: plan.notes,
            validationRequired: plan.validationRequired,
            requiresReview: plan.requiresReview
        )
    }

    /// Concatenates cumulative plans from the unmodified source document while
    /// assigning unique, deterministic operation identifiers across steps.
    nonisolated static func combinePlans(_ plans: [ModificationPlan], summary: String) -> ModificationPlan {
        var operations: [PlanOperation] = []
        for (stepIndex, plan) in plans.enumerated() {
            for (opIndex, rawOp) in plan.operations.enumerated() {
                var op = rawOp
                let baseID = rawOp.id.isEmpty ? "op-\(opIndex + 1)" : rawOp.id
                op.id = plans.count > 1 ? "step-\(stepIndex + 1)-\(baseID)" : baseID
                operations.append(op)
            }
        }
        return ModificationPlan(
            summary: summary,
            operations: operations,
            warnings: plans.flatMap(\.warnings),
            limitations: plans.flatMap(\.limitations),
            notes: plans.flatMap(\.notes)
        )
    }

    // MARK: - Execution & native merge

    func applyPlan() async {
        guard let url = documentURL, let info = documentInfo else { return }
        guard !isExecuting else { return }

        guard let active = activePlan else {
            if !appliedPlans.isEmpty {
                await reapplyHistory()
                return
            }
            present(error: EngineFailure(code: "no_plan",
                                         message: "Generate a plan or select at least one operation first.",
                                         details: nil))
            return
        }

        let nextStack = appliedPlans + [active]
        let combined = Self.combinePlans(nextStack, summary: active.summary)
        let allowUserPaths = combined.operations.contains { $0.type == "merge_documents" }
        let validatedIssues = ModificationPlanValidator.validate(
            combined,
            document: info,
            ocrAvailable: true,
            ocr: ocrResults,
            allowUserPaths: allowUserPaths
        )
        let blocking = validatedIssues.filter { $0.severity == .error }
        guard blocking.isEmpty else {
            planIssues = validatedIssues
            present(error: EngineFailure(
                code: "invalid_plan",
                message: "The plan has \(blocking.count) blocking issue(s). Fix them before applying.",
                details: blocking.map(\.message).joined(separator: "\n")
            ))
            return
        }

        isExecuting = true
        progressMessage = "Applying approved operations"
        defer { isExecuting = false; progressMessage = nil; refreshMemoryUsage() }

        do {
            try await ensureJob(for: url)
            guard let job else { return }
            let result = try await PlanExecutionService.shared.execute(
                plan: combined,
                sourceURL: url,
                job: job,
                pythonExecutable: effectivePython,
                ocrResults: ocrResults,
                ocrLanguage: Self.tesseractLanguage(from: settings.ocrLanguages),
                ocrPreprocess: settings.ocrPreprocess,
                imageQuality: settings.outputQuality,
                compressionLevel: settings.compressionLevel,
                maxPDFSizeMB: settings.maxPDFSizeMB,
                maxPageCount: settings.maxPageCount,
                allowUserPaths: allowUserPaths,
                compareDPI: settings.renderDPI
            )

            executionResult = result
            let preview = previewTarget(for: result, plan: combined)
            modifiedDocument = PDFDocument(url: preview.url)
            validationReport = result.verification
            viewerMode = preview.mode
            lastExportURL = result.outputURL
            appliedPlans = nextStack
            redoPlans = []
            if let sidePDF = preview.sideOutput {
                toastMessage = "Previewing \(sidePDF.lastPathComponent) — use Save… under Additional outputs to export"
            }

            for operation in result.operations {
                let level: LogLevel = operation.isWarning ? .warning : .success
                log(level, "Execute", "\(operation.type ?? "operation"): \(operation.message ?? operation.status ?? "")")
            }
            if let verification = result.verification {
                let level: LogLevel = verification.failed ? .error : (verification.warnings.isEmpty ? .success : .warning)
                log(level, "Validate",
                    "Output validation \(verification.status) · \(verification.passes.count) passed, \(verification.warnings.count) warning(s), \(verification.failures.count) failed")
                for check in verification.failures {
                    log(.error, "Validate", "\(check.name): \(check.detail)")
                }
            }
            log(.success, "Export",
                "Modified PDF ready: \(ByteCountFormatter.string(fromByteCount: Int64(result.outputSize), countStyle: .file)) in \(String(format: "%.1f s", result.duration))")
            if let comparison = result.comparison {
                log(.info, "Compare", comparison.summaryText)
            }
        } catch is CancellationError {
            // Cancelled intentionally.
        } catch {
            log(.error, "Execute", error.localizedDescription)
            present(error: error)
        }
    }

    func mergeWithFiles() {
        guard let sourceURL = documentURL else {
            present(error: EngineFailure(code: "no_document", message: "Open a base PDF first before merging.", details: nil))
            return
        }
        let panel = NSOpenPanel()
        panel.title = "Select PDFs to append to \(sourceURL.lastPathComponent)"
        panel.allowedContentTypes = [.pdf]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }

        var mergeOp = PlanOperation(id: "merge-ui-1", type: "merge_documents")
        mergeOp.files = panel.urls.map(\.standardizedFileURL.path)
        let mergePlan = ModificationPlan(
            summary: "Append \(panel.urls.count) PDF file(s)",
            operations: [mergeOp]
        )

        launchTrackedWork {
            self.isExecuting = true
            self.progressMessage = "Merging \(panel.urls.count) PDF file(s)"
            defer { self.isExecuting = false; self.progressMessage = nil; self.refreshMemoryUsage() }
            do {
                try await self.ensureJob(for: sourceURL)
                guard let job = self.job else { return }
                let result = try await PlanExecutionService.shared.execute(
                    plan: mergePlan,
                    sourceURL: sourceURL,
                    job: job,
                    pythonExecutable: self.effectivePython,
                    ocrLanguage: Self.tesseractLanguage(from: self.settings.ocrLanguages),
                    ocrPreprocess: self.settings.ocrPreprocess,
                    imageQuality: self.settings.outputQuality,
                    compressionLevel: self.settings.compressionLevel,
                    maxPDFSizeMB: self.settings.maxPDFSizeMB,
                    maxPageCount: self.settings.maxPageCount,
                    allowUserPaths: true,
                    compareDPI: self.settings.renderDPI
                )
                self.executionResult = result
                self.validationReport = result.verification
                if let merged = result.sideOutputs.first(where: { $0.lastPathComponent.lowercased().contains("merge") }) {
                    self.modifiedDocument = PDFDocument(url: merged)
                    self.viewerMode = .modified
                    self.toastMessage = "Merged PDF ready (\(merged.lastPathComponent))"
                }
                self.log(.success, "Merge", "Appended \(panel.urls.count) PDF file(s) into workspace side output")
            } catch is CancellationError {
                // Cancelled intentionally.
            } catch {
                self.log(.error, "Merge", error.localizedDescription)
                self.present(error: error)
            }
        }
    }

    func retryValidation() async {
        guard let outputURL = executionResult?.outputURL, !isValidating else { return }
        isValidating = true
        progressMessage = "Re-validating output PDF"
        defer { isValidating = false; progressMessage = nil }
        do {
            var expected: [String: JSONValue] = [
                "ocr_language": .string(Self.tesseractLanguage(from: settings.ocrLanguages))
            ]
            if let sha = documentInfo?.sha256 {
                expected["original_sha256"] = .string(sha)
            }
            let report = try await PDFValidationService.shared.validate(
                url: outputURL,
                expected: expected,
                pythonExecutable: effectivePython
            )
            validationReport = report
            log(report.failed ? .error : .success, "Validate",
                "Re-validation \(report.status) · \(report.checks.count) checks")
        } catch is CancellationError {
            // Cancelled intentionally.
        } catch {
            log(.error, "Validate", error.localizedDescription)
            present(error: error)
        }
    }

    func undoLastChange() async {
        guard let last = appliedPlans.popLast() else { return }
        redoPlans.append(last)
        let ok = await reapplyHistory()
        if !ok {
            appliedPlans.append(redoPlans.removeLast())
        }
    }

    func redoLastChange() async {
        guard let next = redoPlans.popLast() else { return }
        appliedPlans.append(next)
        let ok = await reapplyHistory()
        if !ok {
            redoPlans.append(appliedPlans.removeLast())
        }
    }

    @discardableResult
    private func reapplyHistory() async -> Bool {
        guard let url = documentURL, let info = documentInfo else { return false }
        if appliedPlans.isEmpty {
            modifiedDocument = nil
            executionResult = nil
            validationReport = nil
            viewerMode = .original
            log(.info, "History", "Reverted to the original document preview")
            return true
        }
        let combined = Self.combinePlans(appliedPlans, summary: "Reapplied history")
        let allowUserPaths = combined.operations.contains { $0.type == "merge_documents" }
        let blocking = ModificationPlanValidator.validate(
            combined,
            document: info,
            ocrAvailable: true,
            ocr: ocrResults,
            allowUserPaths: allowUserPaths
        ).filter { $0.severity == .error }
        guard blocking.isEmpty else { return false }

        isExecuting = true
        progressMessage = "Replaying \(appliedPlans.count) change step(s)"
        defer { isExecuting = false; progressMessage = nil; refreshMemoryUsage() }
        do {
            try await ensureJob(for: url)
            guard let job else { return false }
            let result = try await PlanExecutionService.shared.execute(
                plan: combined,
                sourceURL: url,
                job: job,
                pythonExecutable: effectivePython,
                ocrResults: ocrResults,
                ocrLanguage: Self.tesseractLanguage(from: settings.ocrLanguages),
                ocrPreprocess: settings.ocrPreprocess,
                imageQuality: settings.outputQuality,
                compressionLevel: settings.compressionLevel,
                maxPDFSizeMB: settings.maxPDFSizeMB,
                maxPageCount: settings.maxPageCount,
                allowUserPaths: allowUserPaths,
                compareDPI: settings.renderDPI
            )
            executionResult = result
            let preview = previewTarget(for: result, plan: combined)
            modifiedDocument = PDFDocument(url: preview.url)
            validationReport = result.verification
            viewerMode = preview.mode
            return true
        } catch is CancellationError {
            return false
        } catch {
            present(error: error)
            return false
        }
    }

    /// Opens the first generated side-output PDF directly when a plan contains only
    /// non-mutating operations and leaves the base document visually unchanged.
    private func previewTarget(for result: ExecutionResult, plan: ModificationPlan) -> (url: URL, mode: ViewerMode, sideOutput: URL?) {
        let hasMutating = plan.operations.contains { OperationCatalog.definition(for: $0.type)?.mutating == true }
        let hasVisualChanges = !(result.comparison?.changedPages.isEmpty ?? true)
        if !hasMutating, !hasVisualChanges,
           let sidePDF = result.sideOutputs.first(where: { $0.pathExtension.lowercased() == "pdf" }) {
            return (sidePDF, .modified, sidePDF)
        }
        return (result.outputURL, .compare, nil)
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
            _ = try await planner.explain(
                plan: plan,
                instruction: instruction
            ) { [weak self] delta in
                Task { @MainActor in self?.explainText += delta }
            }
        } catch is CancellationError {
            // Cancelled intentionally.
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
        if validationReport?.failed == true {
            present(error: EngineFailure(
                code: "validation_failed",
                message: "Export is blocked because post-edit verification failed. Inspect the validation checks, adjust the plan, and re-apply before exporting.",
                details: validationReport?.failures.map { "\($0.name): \($0.detail)" }.joined(separator: "\n")
            ))
            return
        }
        let panel = NSSavePanel()
        panel.title = "Export corrected PDF"
        panel.nameFieldStringValue = suggestedOutputName()
        panel.allowedContentTypes = [.pdf]
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let destination = panel.url {
            if destination.standardizedFileURL == documentURL?.standardizedFileURL {
                present(error: EngineFailure(
                    code: "overwrite_original_blocked",
                    message: "Refusing to overwrite the original PDF. Choose a new filename or folder.",
                    details: nil
                ))
                return
            }
            do {
                if FileManager.default.fileExists(atPath: destination.path) {
                    try FileManager.default.removeItem(at: destination)
                }
                try FileManager.default.copyItem(at: output, to: destination)
                lastExportURL = destination
                log(.success, "Export", "Saved to \(destination.lastPathComponent)")
                toastMessage = "Saved \(destination.lastPathComponent)"
            } catch {
                present(error: error)
            }
        }
    }

    func revealSideOutput(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func exportSideOutput(_ url: URL) {
        let panel = NSSavePanel()
        panel.title = "Save \(url.lastPathComponent)"
        panel.nameFieldStringValue = url.lastPathComponent
        panel.canCreateDirectories = true
        if let type = UTType(filenameExtension: url.pathExtension) {
            panel.allowedContentTypes = [type]
        }
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.copyItem(at: url, to: destination)
            toastMessage = "Saved \(destination.lastPathComponent)"
        } catch {
            present(error: error)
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
            "operations": executionResult.operations.map { operation in
                ["id": operation.id ?? "", "type": operation.type ?? "",
                 "status": operation.status ?? "", "message": operation.message ?? ""]
            },
            "validation_status": executionResult.verification?.status ?? "unknown",
            "export_blocked": executionResult.verification?.failed ?? false,
            "validation": (executionResult.verification?.checks ?? []).map { check in
                [
                    "id": check.checkID,
                    "name": check.name,
                    "category": check.resolvedCategory.rawValue,
                    "severity": check.resolvedSeverity,
                    "status": check.status,
                    "detail": check.detail,
                    "affected_pages": check.affectedPages ?? []
                ] as [String: Any]
            },
            "warnings": executionResult.warnings,
            "side_outputs": executionResult.sideOutputs.map(\.lastPathComponent),
            "duration_seconds": executionResult.duration,
            "generated_at": ISO8601DateFormatter().string(from: Date())
        ]
        if let comparison = executionResult.comparison {
            report["changed_pages"] = comparison.changedPages
            report["unchanged_pages"] = comparison.unchangedPages
            report["ssim_available"] = comparison.ssimAvailable ?? false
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
        workTask = nil
        Task { await ProcessRunner.shared.cancelAll() }
        isImporting = false
        isInspecting = false
        isPlanning = false
        isExecuting = false
        isRunningOCR = false
        isAnalyzing = false
        isExplaining = false
        isValidating = false
        progressMessage = nil
        log(.warning, "App", "Cancelled the active operation")
    }

    func present(error: Error) {
        if error is CancellationError { return }
        if let failure = error as? EngineFailure,
           let rawDetails = failure.details?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawDetails.isEmpty {
            let safeDetails = AppLogger.sanitize(rawDetails, allowDocumentText: settings.storeDocumentTextInLogs)
            let clipped = safeDetails.count > 600 ? String(safeDetails.prefix(600)) + "…" : safeDetails
            errorMessage = "\(failure.message)\n\n\(clipped)"
        } else {
            errorMessage = error.localizedDescription
        }
        showError = true
    }

    // MARK: - Logging & privacy

    func log(_ level: LogLevel,
             _ category: String,
             _ message: String,
             duration: Double? = nil,
             containsDocumentText: Bool = false) {
        let allowText = settings.storeDocumentTextInLogs || !containsDocumentText
        let safeMessage = AppLogger.sanitize(message, allowDocumentText: allowText)
        let entry = ProcessingLogEntry(
            date: Date(),
            level: level,
            category: category,
            message: safeMessage,
            duration: duration
        )
        logs.append(entry)
        if logs.count > 800 { logs.removeFirst(logs.count - 800) }
        AppLogger.log(level, category: category, message: message, containsDocumentText: containsDocumentText)
    }

    func exportDiagnostics() {
        let panel = NSSavePanel()
        panel.title = "Export sanitised diagnostics"
        panel.nameFieldStringValue = "aaira-diagnostics.txt"
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        let allowText = settings.storeDocumentTextInLogs
        var lines = [
            "Aaira PDF Studio diagnostics",
            "Generated: \(ISO8601DateFormatter().string(from: Date()))",
            "Python: \(AppLogger.sanitize(effectivePython, allowDocumentText: allowText))",
            "Engine: \(AppLogger.sanitize(PythonBridge.resolveEngineScript()?.path ?? "missing", allowDocumentText: allowText))",
            "oMLX: \(settings.ai.baseURLString) · \(connectionState.label)",
            String(format: "Memory: %.1f MB", WorkspaceManager.currentMemoryMB()),
            ""
        ]
        for entry in logs {
            let clean = AppLogger.sanitize(entry.message, allowDocumentText: allowText)
            lines.append("[\(entry.formattedTime)] [\(entry.level.rawValue)] [\(entry.category)] \(clean)")
        }
        try? lines.joined(separator: "\n").write(to: destination, atomically: true, encoding: .utf8)
        toastMessage = "Diagnostics exported"
    }

    func clearLogs() { logs.removeAll() }

    func clearAllHistory() {
        logs.removeAll()
        aiTurns.removeAll()
        recentDocuments.removeAll()
        appliedPlans.removeAll()
        redoPlans.removeAll()
        explainText = ""
        analysisText = ""
        planSource = ""
        UserDefaults.standard.removeObject(forKey: "aaira.recentDocuments")
        toastMessage = "Processing history cleared"
    }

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

    private func reportedContextLength(for modelID: String) -> Int? {
        aiModels.first(where: { $0.id == modelID })?.maxModelLen
    }
}

extension ConnectionState {
    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}
