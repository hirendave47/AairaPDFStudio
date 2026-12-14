import Foundation

struct ValidationCheck: Identifiable, Decodable, Hashable, Sendable {
    var id: String { checkID }
    let checkID: String
    let name: String
    let status: String
    let detail: String

    enum CodingKeys: String, CodingKey {
        case checkID = "id"
        case name, status, detail
    }

    var isFailure: Bool { status == "fail" }
    var isWarning: Bool { status == "warn" }
}

struct ValidationReport: Identifiable, Decodable, Sendable {
    var id = UUID()
    let status: String
    let path: String?
    let pageCount: Int?
    let sha256: String?
    let fileSize: Int?
    let checks: [ValidationCheck]

    enum CodingKeys: String, CodingKey {
        case status, path, sha256, checks
        case pageCount = "page_count"
        case fileSize = "file_size"
    }

    var passed: Bool { status == "passed" || status == "warning" }
    var failures: [ValidationCheck] { checks.filter(\.isFailure) }
    var warnings: [ValidationCheck] { checks.filter(\.isWarning) }
}

struct PlanIssue: Identifiable, Hashable, Sendable {
    enum Severity: String, Sendable { case error, warning, info }
    var id = UUID()
    let severity: Severity
    let message: String
    let operationID: String?
}

struct PageComparison: Decodable, Identifiable, Sendable {
    var id: Int { page }
    let page: Int
    let changed: Bool?
    let differencePercent: Double?
    let changeReason: String?

    enum CodingKeys: String, CodingKey {
        case page, changed
        case differencePercent = "difference_percent"
        case changeReason = "reason"
    }
}

struct ComparisonReport: Decodable, Sendable {
    let pageCountOriginal: Int
    let pageCountModified: Int
    let changedPages: [Int]
    let unchangedPages: [Int]
    let pages: [PageComparison]

    enum CodingKeys: String, CodingKey {
        case pages
        case pageCountOriginal = "page_count_original"
        case pageCountModified = "page_count_modified"
        case changedPages = "changed_pages"
        case unchangedPages = "unchanged_pages"
    }

    var summaryText: String {
        if changedPages.isEmpty { return "No visual differences detected" }
        return "Changed page(s): " + changedPages.map(String.init).joined(separator: ", ")
    }
}
