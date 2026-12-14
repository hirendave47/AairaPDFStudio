import Foundation
import PDFKit

struct InspectionOutcome: Sendable {
    let info: PDFDocumentInfo
    let pdfKitPageCount: Int
    let warnings: [String]
    let duration: Double
}

actor PDFInspectionService {
    static let shared = PDFInspectionService()

    func inspect(url: URL, pythonExecutable: String, maxSizeMB: Int, maxPages: Int) async throws -> InspectionOutcome {
        let start = Date()
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes?[.size] as? NSNumber)?.intValue ?? 0
        if let maximum = Optional(maxSizeMB), maximum > 0, size > maximum * 1_048_576 {
            throw EngineFailure(code: "file_too_large",
                                message: "This PDF is \(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)); the configured limit is \(maxSizeMB) MB.",
                                details: nil)
        }

        guard let pdf = PDFDocument(url: url) else {
            throw EngineFailure(code: "unreadable_pdf",
                                message: "Aaira PDF Studio could not open this file as a PDF.",
                                details: url.lastPathComponent)
        }
        if pdf.isEncrypted && pdf.isLocked {
            throw EngineFailure(code: "encrypted_pdf",
                                message: "This PDF is encrypted. Unlock it in Preview first; the app does not bypass encryption.",
                                details: nil)
        }

        let info = try await PythonBridge.shared.inspect(pdf: url.path, pythonExecutable: pythonExecutable)

        if maxPages > 0 && info.pageCount > maxPages {
            throw EngineFailure(code: "too_many_pages",
                                message: "This document has \(info.pageCount) pages; the configured limit is \(maxPages).",
                                details: nil)
        }

        var warnings: [String] = []
        if info.pageCount != pdf.pageCount {
            warnings.append("PDFKit reports \(pdf.pageCount) pages but the engine reports \(info.pageCount).")
        }
        if info.signatures.signed || info.signatures.hasSignatureFields {
            warnings.append("This document contains digital signature fields. Modifying it will invalidate existing signatures.")
        }
        if info.encrypted {
            warnings.append("The document is encrypted; modifications are blocked by the engine.")
        }
        if info.pageSizeMixed {
            warnings.append("Pages use different dimensions; layout operations may look inconsistent.")
        }

        return InspectionOutcome(info: info, pdfKitPageCount: pdf.pageCount,
                                 warnings: warnings, duration: Date().timeIntervalSince(start))
    }
}
