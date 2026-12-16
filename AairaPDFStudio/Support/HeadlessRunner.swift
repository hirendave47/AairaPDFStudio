import AppKit
import Darwin
import Foundation

/// Command-line execution path used for automated verification and CI.
/// Drives the same services as the UI: inspect → OCR → plan → validate →
/// execute → verify → export.
@MainActor
enum HeadlessRunner {
    static var isHeadless: Bool {
        CommandLine.arguments.contains("--headless")
    }

    private struct Options {
        var pdf: String?
        var instruction: String?
        var output: String?
        var model: String?
        var report: String?
        var skipOCR = false
        var pretty = false
    }

    private static func parse(_ arguments: [String]) -> Options {
        var options = Options()
        var index = 1
        while index < arguments.count {
            let argument = arguments[index]
            func value() -> String? {
                guard index + 1 < arguments.count else { return nil }
                index += 1
                return arguments[index]
            }
            switch argument {
            case "--pdf": options.pdf = value()
            case "--instruction": options.instruction = value()
            case "--output": options.output = value()
            case "--model": options.model = value()
            case "--report": options.report = value()
            case "--skip-ocr": options.skipOCR = true
            case "--pretty": options.pretty = true
            default: break
            }
            index += 1
        }
        return options
    }

    private static func trace(_ message: String) {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let line = "[aaira \(formatter.string(from: Date()))] \(message)\n"
        FileHandle.standardError.write(Data(line.utf8))
        fflush(stderr)
    }

    static func run() async -> Int32 {
        trace("headless start")
        let options = parse(CommandLine.arguments)
        guard let pdfPath = options.pdf, let instruction = options.instruction else {
            writeJSON(["ok": false,
                       "error": "Usage: --headless --pdf <file.pdf> --instruction <text> [--output <file>] [--model <id>] [--report <file>]"])
            return 64
        }

        let settingsStore = SettingsStore()
        if let model = options.model, !model.isEmpty {
            settingsStore.settings.ai.reasoningModel = model
        }
        let state = AppState(settingsStore: settingsStore)
        trace("bootstrapping dependencies and oMLX")
        await state.bootstrap()
        trace("bootstrap complete")

        let sourceURL = URL(fileURLWithPath: pdfPath).standardizedFileURL
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            writeJSON(["ok": false, "error": "PDF not found: \(sourceURL.path)"])
            return 66
        }

        trace("inspecting \(sourceURL.path)")
        await state.openDocument(url: sourceURL)
        trace("inspection finished: \(state.documentInfo?.pageCount ?? -1) pages, ocr=\(state.ocrResults.count)")
        guard let info = state.documentInfo else {
            writeJSON(["ok": false,
                       "stage": "inspection",
                       "error": state.errorMessage ?? "The document could not be inspected.",
                       "logs": logLines(state)])
            return 70
        }

        if !options.skipOCR, info.needsOCR, state.ocrResults.isEmpty {
            trace("running OCR")
            await state.runOCR()
            trace("OCR finished: \(state.ocrResults.count) pages")
        }

        state.instruction = instruction
        trace("requesting plan")
        await state.generatePlan()
        trace("plan finished: \(state.plan?.operations.count ?? -1) operations")

        guard let plan = state.plan else {
            writeJSON(["ok": false,
                       "stage": "planning",
                       "error": state.errorMessage ?? "No plan was generated.",
                       "logs": logLines(state)])
            return 71
        }
        let blockingIssues = state.planIssues.filter { $0.severity == .error }.map(\.message)
        guard blockingIssues.isEmpty else {
            writeJSON(["ok": false,
                       "stage": "validation",
                       "errors": blockingIssues,
                       "plan": planJSON(plan),
                       "logs": logLines(state)])
            return 72
        }

        trace("applying plan")
        await state.applyPlan()
        trace("apply finished: \(state.executionResult?.verification?.status ?? "none")")
        guard let result = state.executionResult else {
            writeJSON(["ok": false,
                       "stage": "execution",
                       "error": state.errorMessage ?? "Execution failed.",
                       "plan": planJSON(plan),
                       "logs": logLines(state)])
            return 73
        }

        let passed = result.verification?.passed ?? false
        var exportedPath: String = result.outputURL.path
        if passed, let output = options.output {
            let destination = URL(fileURLWithPath: output).standardizedFileURL
            if destination == sourceURL {
                writeJSON(["ok": false,
                           "stage": "export",
                           "error": "Refusing to overwrite the original source PDF.",
                           "logs": logLines(state)])
                return 74
            }
            do {
                try? FileManager.default.createDirectory(
                    at: destination.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                if FileManager.default.fileExists(atPath: destination.path) {
                    try FileManager.default.removeItem(at: destination)
                }
                try FileManager.default.copyItem(at: result.outputURL, to: destination)
                exportedPath = destination.path
            } catch {
                writeJSON(["ok": false,
                           "stage": "export",
                           "error": error.localizedDescription,
                           "logs": logLines(state)])
                return 74
            }
        }

        let summary: [String: Any] = [
            "ok": passed,
            "stage": passed ? "complete" : "verification",
            "source": sourceURL.path,
            "source_sha256": info.sha256,
            "output": exportedPath,
            "exported": passed && options.output != nil,
            "output_sha256": result.outputSHA256,
            "output_size": result.outputSize,
            "page_count": result.pageCount,
            "verification": result.verification?.status ?? "unknown",
            "export_blocked": !(result.verification?.passed ?? false),
            "checks": (result.verification?.checks ?? []).map {
                [
                    "id": $0.checkID,
                    "name": $0.name,
                    "category": $0.resolvedCategory.rawValue,
                    "severity": $0.resolvedSeverity,
                    "status": $0.status,
                    "detail": $0.detail,
                    "affected_pages": $0.affectedPages ?? []
                ] as [String: Any]
            },
            "changed_pages": result.comparison?.changedPages ?? [],
            "operations": result.operations.map {
                ["id": $0.id ?? "", "type": $0.type ?? "",
                 "status": $0.status ?? "", "message": $0.message ?? ""]
            },
            "side_outputs": result.sideOutputs.map(\.path),
            "plan": planJSON(plan),
            "model": state.settings.ai.reasoningModel,
            "duration_seconds": result.duration,
            "ocr_pages": state.ocrResults.keys.sorted()
        ]

        let data = try? JSONSerialization.data(
            withJSONObject: summary,
            options: options.pretty ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]
        )
        if let data {
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data("\n".utf8))
            fflush(stdout)
        }
        if let reportPath = options.report {
            try? data?.write(to: URL(fileURLWithPath: reportPath), options: .atomic)
        }

        return passed ? 0 : 75
    }

    private static func planJSON(_ plan: ModificationPlan) -> [[String: Any]] {
        plan.operations.map { operation in
            var dictionary: [String: Any] = ["id": operation.id, "type": operation.type]
            if let pages = operation.pages { dictionary["pages"] = pages.displayLabel }
            if let page = operation.page { dictionary["page"] = page }
            if let target = operation.targetText { dictionary["target_text"] = target }
            if let replacement = operation.replacementText { dictionary["replacement_text"] = replacement }
            if let text = operation.text { dictionary["text"] = text }
            return dictionary
        }
    }

    private static func logLines(_ state: AppState) -> [String] {
        state.logs.suffix(40).map { "[\($0.level.rawValue)] \($0.category): \($0.message)" }
    }

    private static func writeJSON(_ object: [String: Any]) {
        if let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) {
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data("\n".utf8))
            fflush(stdout)
        }
    }
}
