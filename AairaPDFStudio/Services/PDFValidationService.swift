import Foundation

actor PDFValidationService {
    static let shared = PDFValidationService()

    func validate(url: URL,
                  expected: [String: JSONValue],
                  pythonExecutable: String) async throws -> ValidationReport {
        let value = try await PythonBridge.shared.call(
            command: "validate",
            pdf: url.path,
            args: ["expected": .object(expected)],
            pythonExecutable: pythonExecutable,
            timeout: 300
        )
        return try PythonBridge.shared.decode(ValidationReport.self, from: value)
    }

    func validatePlan(_ plan: ModificationPlan,
                      pageCount: Int,
                      allowUserPaths: Bool = false,
                      pythonExecutable: String) async -> [PlanIssue] {
        do {
            let result = try await PythonBridge.shared.validatePlan(
                plan,
                pageCount: pageCount,
                allowUserPaths: allowUserPaths,
                pythonExecutable: pythonExecutable
            )
            if let valid = result["valid"]?.boolValue, !valid {
                return [PlanIssue(
                    severity: .error,
                    message: "Engine schema validation rejected the plan.",
                    operationID: nil
                )]
            }
            return []
        } catch is CancellationError {
            return []
        } catch let failure as EngineFailure {
            if ["missing_engine", "missing_executable", "spawn_failed", "engine_crashed"].contains(failure.code) {
                return [PlanIssue(
                    severity: .warning,
                    message: "Secondary Python plan validation could not run: \(failure.message)",
                    operationID: nil
                )]
            }
            return [PlanIssue(
                severity: .error,
                message: "Engine validation: \(failure.message)",
                operationID: nil
            )]
        } catch {
            return [PlanIssue(
                severity: .warning,
                message: "Secondary Python plan validation unavailable: \(error.localizedDescription)",
                operationID: nil
            )]
        }
    }

    func compare(original: URL,
                 modified: URL,
                 pythonExecutable: String,
                 dpi: Int = 100,
                 previewDirectory: URL? = nil) async throws -> ComparisonReport {
        var args: [String: JSONValue] = [
            "original": .string(original.path),
            "modified": .string(modified.path),
            "dpi": .int(dpi)
        ]
        if let previewDirectory {
            args["preview_dir"] = .string(previewDirectory.path)
        }
        let value = try await PythonBridge.shared.call(
            command: "compare",
            args: args,
            pythonExecutable: pythonExecutable,
            timeout: 300
        )
        return try PythonBridge.shared.decode(ComparisonReport.self, from: value)
    }
}
