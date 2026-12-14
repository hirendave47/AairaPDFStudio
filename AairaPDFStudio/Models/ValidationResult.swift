import Foundation

struct ValidationCheck: Identifiable, Decodable, Hashable, Sendable {
    var id: String { "\(checkID)-\(name)" }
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
    var isPass: Bool { status == "pass" }
}

struct ValidationReport: Identifiable, Decodable, Sendable {
    var id = UUID()
    let status: String
    let path: String?
    let pageCount: Int?
    let sha256: String?
    let fileSize: Int?
    let passedCount: Int?
    let warningCount: Int?
    let failedCount: Int?
    let durationMS: Double?
    let checks: [ValidationCheck]

    enum CodingKeys: String, CodingKey {
        case status, path, sha256, checks
        case pageCount = "page_count"
        case fileSize = "file_size"
        case passedCount = "passed_count"
        case warningCount = "warning_count"
        case failedCount = "failed_count"
        case durationMS = "duration_ms"
    }

    var passed: Bool { (status == "passed" || status == "warning") && failures.isEmpty }
    var failed: Bool { !passed }
    var passes: [ValidationCheck] { checks.filter(\.isPass) }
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

struct DiffRegion: Decodable, Identifiable, Hashable, Sendable {
    var id: String { "\(x0)-\(y0)-\(x1)-\(y1)" }
    let x0: Int
    let y0: Int
    let x1: Int
    let y1: Int
    let pixels: Int
}

struct PageComparison: Decodable, Identifiable, Sendable {
    var id: Int { page }
    let page: Int
    let changed: Bool?
    let differencePercent: Double?
    let changedPixels: Int?
    let pageWidthPx: Int?
    let pageHeightPx: Int?
    let ssim: Double?
    let diffPreview: String?
    let regions: [DiffRegion]?
    let changeReason: String?

    enum CodingKeys: String, CodingKey {
        case page, changed, ssim, regions
        case differencePercent = "difference_percent"
        case changedPixels = "changed_pixels"
        case pageWidthPx = "page_width_px"
        case pageHeightPx = "page_height_px"
        case diffPreview = "diff_preview"
        case changeReason = "reason"
    }
}

struct ComparisonReport: Decodable, Sendable {
    let pageCountOriginal: Int
    let pageCountModified: Int
    let changedPages: [Int]
    let unchangedPages: [Int]
    let ssimAvailable: Bool?
    let pages: [PageComparison]

    enum CodingKeys: String, CodingKey {
        case pages
        case pageCountOriginal = "page_count_original"
        case pageCountModified = "page_count_modified"
        case changedPages = "changed_pages"
        case unchangedPages = "unchanged_pages"
        case ssimAvailable = "ssim_available"
    }

    func pageInfo(for number: Int) -> PageComparison? {
        pages.first { $0.page == number }
    }

    var summaryText: String {
        if changedPages.isEmpty { return "No visual differences detected" }
        return "Changed page(s): " + changedPages.map(String.init).joined(separator: ", ")
    }
}
