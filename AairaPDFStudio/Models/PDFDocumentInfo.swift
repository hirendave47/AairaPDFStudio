import Foundation

struct PDFPageInfo: Codable, Identifiable, Hashable, Sendable {
    var id: Int { number }
    let number: Int
    let width: Double
    let height: Double
    let rotation: Int
    let mediaBox: [Double]
    let cropBox: [Double]
    let hasText: Bool
    let textLength: Int
    let imageCount: Int
    let imageAreaRatio: Double
    let estimatedImageDpi: Double?
    let hasVectorDrawings: Bool
    let annotationCount: Int
    let linkCount: Int
    let classification: String

    var classificationLabel: String {
        switch classification {
        case "text": return "Text"
        case "scanned": return "Scanned"
        case "hybrid": return "Hybrid"
        case "vector": return "Vector"
        case "empty": return "Empty"
        default: return classification.capitalized
        }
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
    var id: String { name ?? UUID().uuidString }
    let name: String?
    let type: String?
    let page: Int?
    let value: String?
    let readOnly: Bool?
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
}

struct PDFSignatureInfo: Codable, Hashable, Sendable {
    let hasSignatureFields: Bool
    let signed: Bool
    let fieldNames: [String]
    let detail: String?

    var summary: String {
        if signed { return "Digitally signed document" }
        if hasSignatureFields { return "Contains signature fields" }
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

    var fileSizeLabel: String {
        ByteCountFormatter.string(fromByteCount: Int64(fileSize), countStyle: .file)
    }

    var classificationLabel: String {
        switch documentClassification {
        case "text": return "Text-based"
        case "scanned": return "Scanned"
        case "hybrid": return "Hybrid"
        case "mixed": return "Mixed"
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

struct DocumentDigest: Sendable {
    let pageCount: Int
    let classification: String
    let pages: [PageDigest]
}

struct PageDigest: Sendable {
    let page: Int
    let text: String
    let ocrText: String?
    let isScanned: Bool
}
