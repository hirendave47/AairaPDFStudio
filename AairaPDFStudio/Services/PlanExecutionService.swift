import Foundation

actor PlanExecutionService {
    static let shared = PlanExecutionService()

    struct EngineExecutionPayload: Decodable {
        let output: String
        let outputSHA256: String
        let outputSize: Int
        let pageCount: Int
        let operations: [OperationExecutionResult]
        let verification: ValidationReport?
        let sideOutputs: [String]
        let warnings: [String]

        enum CodingKeys: String, CodingKey {
            case output, operations, verification, warnings
            case outputSHA256 = "output_sha256"
            case outputSize = "output_size"
            case pageCount = "page_count"
            case sideOutputs = "side_outputs"
        }
    }

    func execute(plan: ModificationPlan,
                 sourceURL: URL,
                 job: WorkspaceJob,
                 pythonExecutable: String,
                 ocrResults: [Int: OCRPageResult] = [:],
                 ocrLanguage: String = "eng",
                 ocrPreprocess: OCRPreprocessOptions = OCRPreprocessOptions(),
                 imageQuality: Int = 92,
                 compressionLevel: String = "lossless",
                 maxPDFSizeMB: Int = 250,
                 maxPageCount: Int = 500,
                 allowUserPaths: Bool = false,
                 compareDPI: Int = 100) async throws -> ExecutionResult {
        let start = Date()
        let preSourceSHA = try DocumentIntegrityService.sha256(of: sourceURL)

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let decoder = JSONDecoder()

        var operations: [JSONValue] = []
        for operation in plan.operations {
            let data = try encoder.encode(operation)
            operations.append(try decoder.decode(JSONValue.self, from: data))
        }

        var args: [String: JSONValue] = [
            "schema_version": .string(plan.schemaVersion),
            "operations": .array(operations),
            "job_dir": .string(job.directory.path),
            "ocr_language": .string(ocrLanguage),
            "image_quality": .int(imageQuality),
            "compression_level": .string(compressionLevel),
            "max_pdf_bytes": .int(max(0, maxPDFSizeMB) * 1_048_576),
            "max_page_count": .int(max(0, maxPageCount)),
            "allow_user_paths": .bool(allowUserPaths)
        ]
        if let prep = ocrPreprocess.asJSONValue {
            args["ocr_preprocess"] = prep
        }
        if let sidecarURL = try? await WorkspaceManager.shared.writeOCRSidecar(ocrResults, to: job) {
            args["ocr_sidecar"] = .string(sidecarURL.path)
        }

        let response = try await PythonBridge.shared.call(
            command: "execute",
            pdf: sourceURL.path,
            output: job.outputURL.path,
            args: args,
            pythonExecutable: pythonExecutable,
            timeout: 900
        )

        let postSourceSHA = (try? DocumentIntegrityService.sha256(of: sourceURL)) ?? ""
        if postSourceSHA != preSourceSHA {
            throw EngineFailure(
                code: "source_modified",
                message: "Integrity check failed: the source PDF checksum changed during execution.",
                details: "Expected \(preSourceSHA), found \(postSourceSHA)."
            )
        }

        let payload: EngineExecutionPayload
        do {
            payload = try PythonBridge.shared.decode(EngineExecutionPayload.self, from: response)
        } catch {
            throw EngineFailure(
                code: "invalid_execution_response",
                message: "The engine did not return an execution report.",
                details: error.localizedDescription
            )
        }

        var comparison: ComparisonReport?
        if let comparisonValue = try? await PythonBridge.shared.call(
            command: "compare",
            args: [
                "original": .string(sourceURL.path),
                "modified": .string(payload.output),
                "dpi": .int(max(72, min(150, compareDPI))),
                "preview_dir": .string(job.previewDirectory.path)
            ],
            pythonExecutable: pythonExecutable,
            timeout: 300
        ) {
            comparison = try? PythonBridge.shared.decode(ComparisonReport.self, from: comparisonValue)
        }

        let outputURL = URL(fileURLWithPath: payload.output)
        let result = ExecutionResult(
            outputURL: outputURL,
            outputSHA256: payload.outputSHA256,
            outputSize: payload.outputSize,
            pageCount: payload.pageCount,
            operations: payload.operations,
            verification: payload.verification,
            sideOutputs: payload.sideOutputs.map { URL(fileURLWithPath: $0) },
            warnings: payload.warnings,
            duration: Date().timeIntervalSince(start),
            comparison: comparison
        )

        let checksJSON: [JSONValue] = (payload.verification?.checks ?? []).map { check in
            .object([
                "id": .string(check.checkID),
                "name": .string(check.name),
                "category": .string(check.resolvedCategory.rawValue),
                "severity": .string(check.resolvedSeverity),
                "status": .string(check.status),
                "detail": .string(check.detail),
                "affected_pages": .array((check.affectedPages ?? []).map { .int($0) })
            ])
        }
        let iso = ISO8601DateFormatter()
        let report: [String: JSONValue] = [
            "generated_at": .string(iso.string(from: Date())),
            "output": .string(payload.output),
            "output_sha256": .string(payload.outputSHA256),
            "original": .string(sourceURL.path),
            "original_sha256": .string(preSourceSHA),
            "page_count": .int(payload.pageCount),
            "verification": .object([
                "status": .string(payload.verification?.status ?? "unknown"),
                "export_blocked": .bool(payload.verification?.failed ?? false),
                "passed_count": .int(payload.verification?.passedCount ?? payload.verification?.passes.count ?? 0),
                "warning_count": .int(payload.verification?.warningCount ?? payload.verification?.warnings.count ?? 0),
                "failed_count": .int(payload.verification?.failedCount ?? payload.verification?.failures.count ?? 0),
                "checks": .array(checksJSON)
            ]),
            "warnings": .array(payload.warnings.map { .string($0) }),
            "changed_pages": .array((comparison?.changedPages ?? []).map { .int($0) }),
            "unchanged_pages": .array((comparison?.unchangedPages ?? []).map { .int($0) }),
            "ssim_available": .bool(comparison?.ssimAvailable ?? false),
            "side_outputs": .array(payload.sideOutputs.map { .string($0) }),
            "operations": .array(payload.operations.map { operation in
                .object([
                    "id": .string(operation.id ?? ""),
                    "type": .string(operation.type ?? ""),
                    "status": .string(operation.status ?? ""),
                    "message": .string(operation.message ?? "")
                ])
            }),
            "duration_seconds": .double(result.duration)
        ]
        try? await WorkspaceManager.shared.writeReport(report, to: job)
        return result
    }

    struct DryRunReport: Sendable {
        let failures: [String]
        let warnings: [String]
    }

    /// Executes a candidate plan against a scratch temp file (skipping visual diffing)
    /// so the AI planner can inspect real engine/verification failures before finalizing.
    func dryRun(plan: ModificationPlan,
                sourceURL: URL,
                pythonExecutable: String,
                ocrResults: [Int: OCRPageResult] = [:],
                ocrLanguage: String = "eng") async throws -> DryRunReport {
        let scratchDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aaira-dryrun-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratchDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratchDir) }

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let decoder = JSONDecoder()

        var operations: [JSONValue] = []
        for operation in plan.operations {
            let data = try encoder.encode(operation)
            operations.append(try decoder.decode(JSONValue.self, from: data))
        }

        let outputURL = scratchDir.appendingPathComponent("dryrun.pdf")
        var args: [String: JSONValue] = [
            "schema_version": .string(plan.schemaVersion),
            "operations": .array(operations),
            "job_dir": .string(scratchDir.path),
            "ocr_language": .string(ocrLanguage),
            "image_quality": .int(85),
            "compression_level": .string("lossless"),
            "allow_user_paths": .bool(false)
        ]
        if ocrResults.values.contains(where: { !$0.lines.isEmpty }),
           let sidecarData = try? WorkspaceManager.encodeOCRSidecarData(ocrResults) {
            let sidecarURL = scratchDir.appendingPathComponent("ocr_sidecar.json")
            try? sidecarData.write(to: sidecarURL, options: .atomic)
            args["ocr_sidecar"] = .string(sidecarURL.path)
        }

        let response = try await PythonBridge.shared.call(
            command: "execute",
            pdf: sourceURL.path,
            output: outputURL.path,
            args: args,
            pythonExecutable: pythonExecutable,
            timeout: 180
        )
        let payload = try PythonBridge.shared.decode(EngineExecutionPayload.self, from: response)

        var failures: [String] = []
        var warnings: [String] = []
        for opResult in payload.operations {
            let opLabel = opResult.id ?? opResult.type ?? "operation"
            let msg = opResult.message ?? ""
            if opResult.status == "error" || opResult.isWarning {
                failures.append("Operation [\(opLabel)] (\(opResult.type ?? "")): \(msg.isEmpty ? "returned \(opResult.status ?? "warning")" : msg)")
            }
        }
        if let verification = payload.verification {
            for check in verification.failures {
                let pageTag = check.affectedPagesLabel.map { " (\($0))" } ?? ""
                failures.append("[\(check.resolvedCategory.title.uppercased())] Verification failed (\(check.name)\(pageTag)): \(check.detail)")
            }
            for check in verification.warnings where check.name.hasPrefix("Text present") || check.name.hasPrefix("Text absent") {
                failures.append("Verification warning (\(check.name)): \(check.detail)")
            }
            for check in verification.warnings where !check.name.hasPrefix("Text present") && !check.name.hasPrefix("Text absent") {
                warnings.append("\(check.name): \(check.detail)")
            }
        }
        return DryRunReport(failures: failures, warnings: warnings)
    }
}
