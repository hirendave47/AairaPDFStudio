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
                 ocrLanguage: String = "eng",
                 imageQuality: Int = 92) async throws -> ExecutionResult {
        let start = Date()
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let decoder = JSONDecoder()

        var operations: [JSONValue] = []
        for operation in plan.operations {
            let data = try encoder.encode(operation)
            operations.append(try decoder.decode(JSONValue.self, from: data))
        }

        let args: [String: JSONValue] = [
            "operations": .array(operations),
            "job_dir": .string(job.directory.path),
            "ocr_language": .string(ocrLanguage),
            "image_quality": .int(imageQuality)
        ]

        let response = try await PythonBridge.shared.call(
            command: "execute",
            pdf: sourceURL.path,
            output: job.outputURL.path,
            args: args,
            pythonExecutable: pythonExecutable,
            timeout: 900)

        let payload: EngineExecutionPayload
        do {
            payload = try await PythonBridge.shared.decode(EngineExecutionPayload.self, from: response)
        } catch {
            throw EngineFailure(code: "invalid_execution_response",
                                message: "The engine did not return an execution report.",
                                details: error.localizedDescription)
        }

        var comparison: ComparisonReport?
        if let comparisonValue = try? await PythonBridge.shared.call(
            command: "compare",
            args: ["original": .string(sourceURL.path),
                   "modified": .string(payload.output),
                   "dpi": .int(100),
                   "preview_dir": .string(job.previewDirectory.path)],
            pythonExecutable: pythonExecutable,
            timeout: 300) {
            comparison = try? await PythonBridge.shared.decode(ComparisonReport.self,
                                                               from: comparisonValue)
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
            comparison: comparison)

        let report: [String: JSONValue] = [
            "output": .string(payload.output),
            "output_sha256": .string(payload.outputSHA256),
            "original": .string(sourceURL.path),
            "original_sha256": .string((try? DocumentIntegrityService.sha256(of: sourceURL)) ?? ""),
            "page_count": .int(payload.pageCount),
            "verification": .object(["status": .string(payload.verification?.status ?? "unknown")]),
            "operations": .array(payload.operations.map { operation in
                .object(["id": .string(operation.id ?? ""),
                         "type": .string(operation.type ?? ""),
                         "status": .string(operation.status ?? ""),
                         "message": .string(operation.message ?? "")])
            }),
            "duration_seconds": .double(result.duration)
        ]
        try? await WorkspaceManager.shared.writeReport(report, to: job)
        return result
    }
}
