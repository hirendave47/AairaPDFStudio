import Foundation

struct PDFPageImageInfo: Codable, Hashable, Sendable {
    let width: Int
    let height: Int
    let bpc: Int?
    let colorspace: String?
    let estimatedDpi: Double?
    let bbox: [Double]?
}

struct PDFPageAnnotationInfo: Codable, Hashable, Sendable {
    let type: String?
    let content: String?
    let rect: [Double]?
}

struct PDFPageLinkInfo: Codable, Hashable, Sendable {
    let uri: String?
    let targetPage: Int?
    let rect: [Double]?
}

struct PDFSecondaryVerification: Codable, Hashable, Sendable {
    let pdfinfoPages: Int?
    let pdfinfoVersion: String?
    let pdfinfoEncrypted: String?
    let pdfinfoWarning: String?
    let qpdfStatus: String?
    let qpdfDetail: String?
    let pdffontsCount: Int?
}

struct PDFPageInfo: Codable, Identifiable, Hashable, Sendable {
    var id: Int { number }
    let number: Int
    let width: Double
    let height: Double
    let orientation: String?
    let rotation: Int
    let mediaBox: [Double]
    let cropBox: [Double]
    let hasText: Bool
    let textLength: Int
    let imageCount: Int
    let imageAreaRatio: Double
    let estimatedImageDpi: Double?
    let images: [PDFPageImageInfo]?
    let hasVectorDrawings: Bool
    let annotationCount: Int
    let annotations: [PDFPageAnnotationInfo]?
    let linkCount: Int
    let links: [PDFPageLinkInfo]?
    let classification: String
    let error: String?

    var classificationLabel: String {
        switch classification {
        case "text": return "Text"
        case "scanned": return "Scanned"
        case "hybrid": return "Hybrid"
        case "vector": return "Vector"
        case "empty": return "Empty"
        case "damaged": return "Damaged"
        default: return classification.capitalized
        }
    }

    var orientationLabel: String {
        if let orientation, !orientation.isEmpty { return orientation.capitalized }
        if abs(width - height) < 1 { return "Square" }
        return width > height ? "Landscape" : "Portrait"
    }

    var sizeLabel: String {
        String(format: "%.0f × %.0f pt", width, height)
    }
}

struct PDFFontInfo: Codable, Identifiable, Hashable, Sendable {
    var id: String { "\(reference)-\(baseFont)" }
    let page: Int
    let reference: Int
    let type: String
    let baseFont: String
    let encoding: String?
    let embedded: Bool
}

struct PDFFormField: Codable, Identifiable, Hashable, Sendable {
    var id: String { "\(page ?? 0)-\(name ?? "unnamed")" }
    let name: String?
    let type: String?
    let page: Int?
    let value: JSONValue?
    let readOnly: Bool?

    var displayValue: String { value?.displayString ?? "" }
}

struct PDFBookmark: Codable, Identifiable, Hashable, Sendable {
    var id: String { "\(page)-\(title)" }
    let level: Int
    let title: String
    let page: Int
}

struct PDFPermissions: Codable, Hashable, Sendable {
    let encrypted: Bool
    let restricted: Bool?
    let canPrint: Bool?
    let canCopy: Bool?
    let canAnnotate: Bool?
    let canModify: Bool?
    let linearized: Bool?
}

struct PDFSignatureInfo: Codable, Hashable, Sendable {
    let hasSignatureFields: Bool
    let signed: Bool
    let fieldNames: [String]
    let detail: String?
    var visualMarks: [ProtectedRegion]? = nil

    var hasVisualAuthorizationMarks: Bool {
        !(visualMarks ?? []).isEmpty
    }

    var summary: String {
        if signed { return "Digitally signed document" }
        if hasSignatureFields { return "Contains signature fields" }
        if hasVisualAuthorizationMarks { return "No digital signature (visual stamp/signature detected)" }
        return "No digital signature"
    }
}

struct PDFDocumentInfo: Codable, Identifiable, Hashable, Sendable {
    var id: String { path }
    let path: String
    let fileSize: Int
    let sha256: String
    let pdfVersion: String?
    let pageCount: Int
    let pageSizeMixed: Bool
    let documentClassification: String
    let hasTextLayer: Bool
    let hasImages: Bool
    let totalTextLength: Int
    let pages: [PDFPageInfo]
    let fonts: [PDFFontInfo]
    let formFields: [PDFFormField]
    let bookmarks: [PDFBookmark]
    let metadata: [String: String]
    let permissions: PDFPermissions
    let signatures: PDFSignatureInfo
    let encrypted: Bool
    let pageTexts: [String: String]?
    let secondaryVerification: PDFSecondaryVerification?
    var protectedRegions: [ProtectedRegion]? = nil

    var fileSizeLabel: String {
        ByteCountFormatter.string(fromByteCount: Int64(fileSize), countStyle: .file)
    }

    var classificationLabel: String {
        switch documentClassification {
        case "text": return "Text-based"
        case "scanned": return "Scanned"
        case "hybrid": return "Hybrid"
        case "mixed": return "Mixed"
        case "damaged": return "Damaged"
        default: return documentClassification.capitalized
        }
    }

    var needsOCR: Bool {
        !hasTextLayer || pages.contains { $0.classification == "scanned" }
    }

    func text(forPage number: Int) -> String {
        pageTexts?[String(number)] ?? ""
    }
}
