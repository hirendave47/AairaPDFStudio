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
            timeout: 300)
        return try await PythonBridge.shared.decode(ValidationReport.self, from: value)
    }

    func compare(original: URL,
                 modified: URL,
                 pythonExecutable: String,
                 dpi: Int = 100) async throws -> ComparisonReport {
        let value = try await PythonBridge.shared.call(
            command: "compare",
            args: ["original": .string(original.path),
                   "modified": .string(modified.path),
                   "dpi": .int(dpi)],
            pythonExecutable: pythonExecutable,
            timeout: 300)
        return try await PythonBridge.shared.decode(ComparisonReport.self, from: value)
    }

    func structuralSummary(url: URL) async -> [String: String] {
        let pdfinfo = "/opt/homebrew/bin/pdfinfo"
        guard FileManager.default.isExecutableFile(atPath: pdfinfo),
              let result = try? await ProcessRunner.shared.run(executable: pdfinfo,
                                                               arguments: [url.path],
                                                               timeout: 30) else { return [:] }
        var output: [String: String] = [:]
        for line in result.stdout.split(separator: "\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2 {
                output[parts[0].trimmingCharacters(in: .whitespaces).lowercased()] =
                    parts[1].trimmingCharacters(in: .whitespaces)
            }
        }
        return output
    }
}
