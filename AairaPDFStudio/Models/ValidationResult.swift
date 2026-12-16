import Foundation

enum ValidationCategory: String, CaseIterable, Codable, Identifiable, Sendable {
    case structural
    case semantic
    case typography
    case layout
    case financial
    case integrity

    var id: String { rawValue }

    var title: String {
        switch self {
        case .structural: return "Structural"
        case .semantic: return "Semantic"
        case .typography: return "Typography"
        case .layout: return "Layout"
        case .financial: return "Financial"
        case .integrity: return "Document Integrity"
        }
    }

    var systemImage: String {
        switch self {
        case .structural: return "doc.badge.gearshape"
        case .semantic: return "text.magnifyingglass"
        case .typography: return "textformat"
        case .layout: return "rectangle.3.group"
        case .financial: return "indianrupeesign.circle"
        case .integrity: return "checkmark.seal"
        }
    }
}

struct ValidationCheck: Identifiable, Decodable, Hashable, Sendable {
    var id: String { "\(checkID)-\(name)" }
    let checkID: String
    let name: String
    let status: String
    let detail: String
    let category: String?
    let severity: String?
    let affectedPages: [Int]?

    init(checkID: String,
         name: String,
         status: String,
         detail: String,
         category: String? = nil,
         severity: String? = nil,
         affectedPages: [Int]? = nil) {
        self.checkID = checkID
        self.name = name
        self.status = status
        self.detail = detail
        self.category = category
        self.severity = severity
        self.affectedPages = affectedPages
    }

    enum CodingKeys: String, CodingKey {
        case checkID = "id"
        case name, status, detail, category, severity
        case affectedPages = "affected_pages"
    }

    var isFailure: Bool { status == "fail" || severity == "critical" }
    var isWarning: Bool { !isFailure && (status == "warn" || severity == "warning") }
    var isPass: Bool { !isFailure && !isWarning }

    var resolvedCategory: ValidationCategory {
        if let category, let parsed = ValidationCategory(rawValue: category.lowercased()) {
            return parsed
        }
        if checkID.hasPrefix("calc:") { return .financial }
        if checkID.hasPrefix("absent:") || checkID.hasPrefix("present:")
            || checkID.hasPrefix("rotation:") || checkID == "unchanged_text" {
            return .semantic
        }
        if checkID == "fonts" || checkID == "missing_glyphs" || checkID == "font_consistency" {
            return .typography
        }
        if checkID.contains("page_size") || checkID == "text_overflow" || checkID == "page_bounds"
            || checkID == "overlapping_text" || checkID == "table_boundaries" || checkID == "approved_regions" {
            return .layout
        }
        if checkID == "source_preserved" || checkID == "signature_invalidation" || checkID == "protected_regions" {
            return .integrity
        }
        return .structural
    }

    var resolvedSeverity: String {
        if let severity, !severity.isEmpty { return severity.lowercased() }
        if isFailure { return "critical" }
        if isWarning { return "warning" }
        return "info"
    }

    var affectedPagesLabel: String? {
        guard let pages = affectedPages, !pages.isEmpty else { return nil }
        return pages.count == 1
            ? "Page \(pages[0])"
            : "Pages " + pages.map(String.init).joined(separator: ", ")
    }
}

struct ValidationCategorySummary: Decodable, Hashable, Sendable {
    let status: String
    let passedCount: Int
    let warningCount: Int
    let failedCount: Int
    let criticalCount: Int
    let affectedPages: [Int]?

    enum CodingKeys: String, CodingKey {
        case status
        case passedCount = "passed_count"
        case warningCount = "warning_count"
        case failedCount = "failed_count"
        case criticalCount = "critical_count"
        case affectedPages = "affected_pages"
    }
}

struct ValidationReport: Identifiable, Decodable, Sendable {
    var id = UUID()
    let status: String
    let exportBlocked: Bool?
    let path: String?
    let pageCount: Int?
    let sha256: String?
    let fileSize: Int?
    let passedCount: Int?
    let warningCount: Int?
    let failedCount: Int?
    let durationMS: Double?
    let checks: [ValidationCheck]
    let categories: [String: ValidationCategorySummary]?

    enum CodingKeys: String, CodingKey {
        case status, path, sha256, checks, categories
        case exportBlocked = "export_blocked"
        case pageCount = "page_count"
        case fileSize = "file_size"
        case passedCount = "passed_count"
        case warningCount = "warning_count"
        case failedCount = "failed_count"
        case durationMS = "duration_ms"
    }

    var passed: Bool {
        !(exportBlocked ?? false) && (status == "passed" || status == "warning") && failures.isEmpty
    }
    var failed: Bool { !passed }
    var passes: [ValidationCheck] { checks.filter(\.isPass) }
    var failures: [ValidationCheck] { checks.filter(\.isFailure) }
    var warnings: [ValidationCheck] { checks.filter(\.isWarning) }

    func checks(in category: ValidationCategory) -> [ValidationCheck] {
        checks.filter { $0.resolvedCategory == category }
    }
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
