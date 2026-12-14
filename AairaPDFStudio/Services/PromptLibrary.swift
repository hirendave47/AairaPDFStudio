import Foundation

enum PromptLibrary {
    static func systemPrompt() -> String {
        let template = load("planner_system") ?? fallbackSystemPrompt
        return template.replacingOccurrences(of: "{{CATALOG}}",
                                             with: OperationCatalog.catalogPromptTable())
    }

    static func explainSystemPrompt() -> String {
        load("explain_system") ?? "Explain the PDF modification plan concisely and accurately."
    }

    static func load(_ name: String) -> String? {
        let candidates: [URL?] = [
            Bundle.main.url(forResource: name, withExtension: "txt", subdirectory: "Prompts"),
            Bundle.main.resourceURL?.appendingPathComponent("Prompts/\(name).txt"),
            Bundle.main.url(forResource: name, withExtension: "txt")
        ]
        for case let url? in candidates {
            if let text = try? String(contentsOf: url, encoding: .utf8), !text.isEmpty {
                return text
            }
        }
        return nil
    }

    private static let fallbackSystemPrompt = """
    You are a local PDF modification planning assistant. Return only JSON with
    schema_version, summary, operations, warnings and requires_review. Use only
    these operations: \(OperationCatalog.definitions.map(\.type).joined(separator: ", ")).
    Never write code, paths or guesses.
    """

    // MARK: - Document context

    static func documentContext(document: PDFDocumentInfo,
                                ocr: [Int: OCRPageResult],
                                characterBudget: Int = 12000) -> String {
        var lines: [String] = []
        lines.append("DOCUMENT: \(URL(fileURLWithPath: document.path).lastPathComponent)")
        lines.append("Pages: \(document.pageCount) · Classification: \(document.classificationLabel) · Size: \(document.fileSizeLabel)")
        if let title = document.metadata["title"], !title.isEmpty {
            lines.append("Embedded title: \(title)")
        }
        if document.signatures.hasSignatureFields {
            lines.append("Signature status: \(document.signatures.summary)")
        }

        lines.append("")
        lines.append("PAGE INVENTORY:")
        for page in document.pages {
            var detail = "Page \(page.number): \(page.classificationLabel), \(Int(page.width))×\(Int(page.height)) pt"
            if page.rotation != 0 { detail += ", rotation \(page.rotation)°" }
            if page.textLength > 0 { detail += ", \(page.textLength) text characters" }
            if page.imageCount > 0 { detail += ", \(page.imageCount) image(s)" }
            lines.append(detail)
        }

        lines.append("")
        lines.append("EXTRACTED CONTENT:")
        var remaining = characterBudget
        for page in document.pages where remaining > 200 {
            let nativeText = document.text(forPage: page.number)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !nativeText.isEmpty {
                let snippet = String(nativeText.prefix(min(1800, remaining)))
                remaining -= snippet.count
                lines.append("--- Page \(page.number) text ---")
                lines.append(snippet)
            }
            if let ocrResult = ocr[page.number], !ocrResult.lines.isEmpty {
                let limit = min(40, ocrResult.lines.count)
                lines.append("--- Page \(page.number) OCR (Apple Vision, confidence \(String(format: "%.2f", ocrResult.averageConfidence))) ---")
                for line in ocrResult.lines.prefix(limit) {
                    let rect = String(format: "[%.1f, %.1f, %.1f, %.1f]",
                                      line.rect.minX, line.rect.minY, line.rect.maxX, line.rect.maxY)
                    let entry = "\(rect) \(line.text)"
                    guard remaining > entry.count else { break }
                    remaining -= entry.count
                    lines.append(entry)
                }
            }
        }

        if document.formFields.isEmpty == false {
            lines.append("")
            lines.append("FORM FIELDS: " + document.formFields.compactMap(\.name).joined(separator: ", "))
        }
        return lines.joined(separator: "\n")
    }

    static func planUserPrompt(instruction: String,
                               document: PDFDocumentInfo,
                               ocr: [Int: OCRPageResult]) -> String {
        """
        USER INSTRUCTION:
        \(instruction)

        \(documentContext(document: document, ocr: ocr))

        Produce the modification plan JSON now. Remember: only JSON, only registry operations, no paths, no code.
        """
    }

    static func retryPrompt(original: String,
                            previousResponse: String,
                            issues: [PlanIssue]) -> String {
        let issueList = issues.prefix(12).map { "• \($0.message)" }.joined(separator: "\n")
        return """
        Your previous plan could not be executed:

        \(issueList)

        Previous response:
        \(previousResponse.prefix(3000))

        Fix every error and return the complete corrected plan as JSON only.
        Original instruction:
        \(original.prefix(2000))
        """
    }
}
