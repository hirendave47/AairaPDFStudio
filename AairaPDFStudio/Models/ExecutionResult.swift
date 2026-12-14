import Foundation

struct OperationExecutionResult: Identifiable, Decodable, Sendable {
    let id: String?
    let type: String?
    let status: String?
    let message: String?
    let pages: [Int]?
    let details: JSONValue?
    let outputs: [String]?

    var isWarning: Bool { status == "warning" }
    var isOK: Bool { status == "ok" }
}

struct ExecutionResult: Sendable {
    let outputURL: URL
    let outputSHA256: String
    let outputSize: Int
    let pageCount: Int
    let operations: [OperationExecutionResult]
    let verification: ValidationReport?
    let sideOutputs: [URL]
    let warnings: [String]
    let duration: Double
    let comparison: ComparisonReport?
}

struct EngineFailure: LocalizedError, Sendable {
    let code: String
    let message: String
    let details: String?

    var errorDescription: String? { message }
    var failureReason: String? { details }
}
