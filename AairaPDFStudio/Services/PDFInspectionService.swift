import Foundation
import PDFKit

struct InspectionOutcome: Sendable {
    let info: PDFDocumentInfo
    let pdfKitPageCount: Int
    let warnings: [String]
    let duration: Double
    let fromCache: Bool

    init(info: PDFDocumentInfo, pdfKitPageCount: Int, warnings: [String], duration: Double, fromCache: Bool = false) {
        self.info = info
        self.pdfKitPageCount = pdfKitPageCount
        self.warnings = warnings
        self.duration = duration
        self.fromCache = fromCache
    }
}

actor PDFInspectionService {
    static let shared = PDFInspectionService()

    func inspect(url: URL,
                 pythonExecutable: String,
                 maxSizeMB: Int,
                 maxPages: Int,
                 bypassCache: Bool = false) async throws -> InspectionOutcome {
        let start = Date()
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes?[.size] as? NSNumber)?.intValue ?? 0
        if maxSizeMB > 0, size > maxSizeMB * 1_048_576 {
            throw EngineFailure(
                code: "file_too_large",
                message: "This PDF is \(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)); the configured limit is \(maxSizeMB) MB.",
                details: nil
            )
        }

        if let freeBytes = await WorkspaceManager.shared.availableDiskBytes(),
           freeBytes < max(Int64(50 * 1_048_576), Int64(size) * 2) {
            throw EngineFailure(
                code: "insufficient_disk_space",
                message: "Low free disk space in the workspace volume (\(ByteCountFormatter.string(fromByteCount: freeBytes, countStyle: .file)) available). Free space or choose another working directory in Settings.",
                details: nil
            )
        }

        guard let pdf = PDFDocument(url: url) else {
            throw EngineFailure(
                code: "unreadable_pdf",
                message: "Aaira PDF Studio could not open this file as a PDF.",
                details: url.lastPathComponent
            )
        }
        if pdf.isEncrypted && pdf.isLocked {
            throw EngineFailure(
                code: "encrypted_pdf",
                message: "This PDF is encrypted. Unlock it in Preview first; the app does not bypass encryption.",
                details: nil
            )
        }

        let sha = try? DocumentIntegrityService.sha256(of: url)
        var info: PDFDocumentInfo?
        var fromCache = false
        if !bypassCache, let sha {
            if let cached = await WorkspaceManager.shared.cachedInspection(
                sha256: sha, expectedPath: url.path, expectedSize: size
            ) {
                info = cached
                fromCache = true
            }
        }

        let resolvedInfo: PDFDocumentInfo
        if let info {
            resolvedInfo = info
        } else {
            let fresh = try await PythonBridge.shared.inspect(
                pdf: url.path,
                pythonExecutable: pythonExecutable,
                maxPDFBytes: maxSizeMB > 0 ? maxSizeMB * 1_048_576 : nil,
                maxPageCount: maxPages > 0 ? maxPages : nil
            )
            await WorkspaceManager.shared.saveInspection(fresh)
            resolvedInfo = fresh
        }

        if maxPages > 0 && resolvedInfo.pageCount > maxPages {
            throw EngineFailure(
                code: "too_many_pages",
                message: "This document has \(resolvedInfo.pageCount) pages; the configured limit is \(maxPages).",
                details: nil
            )
        }

        var warnings: [String] = []
        if resolvedInfo.pageCount != pdf.pageCount {
            warnings.append("PDFKit reports \(pdf.pageCount) pages but the engine reports \(resolvedInfo.pageCount).")
        }
        if resolvedInfo.encrypted {
            warnings.append("This document uses PDF encryption metadata; verify permissions before saving changes.")
        }
        if resolvedInfo.signatures.signed {
            warnings.append("This PDF is cryptographically signed. Modifying it will invalidate digital signatures in the new copy; the original signed file remains untouched.")
        } else if resolvedInfo.signatures.hasSignatureFields {
            warnings.append("This PDF contains digital signature fields. Modifying it may invalidate or affect signature verification.")
        }
        if resolvedInfo.signatures.hasVisualAuthorizationMarks {
            warnings.append("Visual authorization mark(s) (signature, seal, or stamp) were detected. Materially altered records require fresh authorisation.")
        }
        if resolvedInfo.pageSizeMixed {
            warnings.append("Pages use different dimensions; layout operations may look inconsistent.")
        }
        let damagedPages = resolvedInfo.pages.filter { $0.classification == "damaged" }.map(\.number)
        if !damagedPages.isEmpty {
            let list = damagedPages.map(String.init).joined(separator: ", ")
            warnings.append("Damaged or unreadable content detected on page(s): \(list).")
        }
        if let qpdf = resolvedInfo.secondaryVerification?.qpdfStatus, qpdf == "error" {
            warnings.append("QPDF reported structural issues while inspecting this PDF.")
        }

        return InspectionOutcome(
            info: resolvedInfo,
            pdfKitPageCount: pdf.pageCount,
            warnings: warnings,
            duration: Date().timeIntervalSince(start),
            fromCache: fromCache
        )
    }
}
