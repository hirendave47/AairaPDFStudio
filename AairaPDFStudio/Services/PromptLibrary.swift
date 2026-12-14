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

    static func analyzeSystemPrompt() -> String {
        """
        You are a careful local PDF analyst. Summarize the document structure, document type, \
        key dates/entities/totals visible in the provided text or OCR, any potential issues \
        (scanned pages, low-confidence OCR, missing text layers, digital signatures, mixed page sizes), \
        and never fabricate numbers or claim edits were already performed.
        """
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
    schema_version, summary, operations, warnings, validation_required and requires_review.
    Use only registered operations and never write code, paths or guesses.
    """

    /// Computes a safe document-context character budget from the configured model
    /// context window and requested completion token cap (~3 characters per token
    /// conservative estimate, reserving headroom for the system prompt and JSON schema).
    static func characterBudget(contextLength: Int, maxTokens: Int) -> Int {
        let overheadTokens = 2_800
        let usableTokens = max(1_500, contextLength - max(512, maxTokens) - overheadTokens)
        return min(80_000, max(4_500, usableTokens * 3))
    }

    // MARK: - Document context

    static func documentContext(document: PDFDocumentInfo,
                                ocr: [Int: OCRPageResult],
                                instruction: String = "",
                                characterBudget: Int = 12_000) -> String {
        var lines: [String] = []
        lines.append("DOCUMENT: \(URL(fileURLWithPath: document.path).lastPathComponent)")
        var summary = "Pages: \(document.pageCount) · Classification: \(document.classificationLabel) · Size: \(document.fileSizeLabel)"
        if let version = document.pdfVersion, !version.isEmpty {
            summary += " · PDF \(version)"
        }
        lines.append(summary)
        if let title = document.metadata["title"], !title.isEmpty {
            lines.append("Embedded title: \(title)")
        }
        if document.signatures.hasSignatureFields || document.signatures.signed {
            lines.append("Signature status: \(document.signatures.summary)")
        }
        lines.append("")
        lines.append("PAGE INVENTORY:")
        let inventoryLimit = min(document.pages.count, 100)
        for page in document.pages.prefix(inventoryLimit) {
            var detail = "Page \(page.number): \(page.classificationLabel), \(page.orientationLabel), \(Int(page.width))×\(Int(page.height)) pt"
            if page.rotation != 0 { detail += ", rotation \(page.rotation)°" }
            if page.textLength > 0 { detail += ", \(page.textLength) text chars" }
            if page.imageCount > 0 { detail += ", \(page.imageCount) image(s)" }
            if let error = page.error, !error.isEmpty { detail += ", warning: \(error)" }
            lines.append(detail)
        }
        if document.pages.count > inventoryLimit {
            lines.append("… \(document.pages.count - inventoryLimit) additional page(s) omitted from inventory.")
        }

        // Prioritize pages mentioned in the user instruction or sharing distinctive
        // query tokens, then distribute the remaining budget across all pages in order.
        let orderedPages = prioritizedPages(document: document, ocr: ocr, instruction: instruction)
        let pageCount = max(1, orderedPages.count)
        let basePerPage = max(350, min(3_200, characterBudget / pageCount))

        var chunks: [Int: [String]] = [:]
        var remaining = max(600, characterBudget)
        var omittedPages: [Int] = []

        for entry in orderedPages {
            guard remaining > 160 else {
                omittedPages.append(entry.page.number)
                continue
            }
            let allowance = entry.score > 0
                ? min(remaining, max(basePerPage * 2, 2_400))
                : min(remaining, basePerPage)
            var section: [String] = []
            var used = 0

            let nativeText = document.text(forPage: entry.page.number)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !nativeText.isEmpty {
                let header = "--- Page \(entry.page.number) text ---"
                let snippetLimit = max(80, allowance - header.count - 8)
                let snippet = String(nativeText.prefix(snippetLimit))
                section.append(header)
                section.append(snippet.count < nativeText.count ? snippet + "…" : snippet)
                used += header.count + snippet.count
            }

            if let ocrResult = ocr[entry.page.number], !ocrResult.lines.isEmpty, used + 80 < allowance {
                let conf = String(format: "%.2f", ocrResult.averageConfidence)
                let header = "--- Page \(entry.page.number) OCR (\(ocrResult.engineDisplayName), confidence \(conf)) ---"
                section.append(header)
                used += header.count
                for line in ocrResult.lines {
                    let rect = String(format: "[%.1f, %.1f, %.1f, %.1f]",
                                      line.rect.minX, line.rect.minY, line.rect.maxX, line.rect.maxY)
                    let row = "\(rect) \(line.text)"
                    if used + row.count + 1 > allowance { break }
                    section.append(row)
                    used += row.count + 1
                }
            }

            if !section.isEmpty {
                chunks[entry.page.number] = section
                remaining -= used
            }
        }

        lines.append("")
        lines.append("EXTRACTED CONTENT:")
        for page in document.pages {
            if let section = chunks[page.number] {
                lines.append(contentsOf: section)
            }
        }
        if !omittedPages.isEmpty {
            let preview = omittedPages.sorted().prefix(15).map(String.init).joined(separator: ", ")
            lines.append("[Context budget reached; remaining text omitted for page(s): \(preview)]")
        }

        if !document.formFields.isEmpty {
            let fieldNames = document.formFields.compactMap { field -> String? in
                guard let name = field.name else { return nil }
                let val = field.displayValue
                return val.isEmpty ? name : "\(name)=\(val)"
            }
            if !fieldNames.isEmpty {
                lines.append("")
                lines.append("FORM FIELDS: " + fieldNames.joined(separator: ", "))
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func prioritizedPages(document: PDFDocumentInfo,
                                         ocr: [Int: OCRPageResult],
                                         instruction: String) -> [(page: PDFPageInfo, score: Int)] {
        let trimmed = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return document.pages.map { ($0, 0) }
        }
        let lowered = trimmed.lowercased()
        let rawTokens = lowered.components(separatedBy: CharacterSet.alphanumerics.inverted)
        let stopWords: Set<String> = [
            "the", "and", "for", "from", "with", "that", "this", "page", "pages",
            "pdf", "all", "text", "remove", "replace", "delete", "add", "update"
        ]
        let tokens = Set(rawTokens.filter { $0.count >= 3 && !stopWords.contains($0) })

        var explicitPages = Set<Int>()
        if let regex = try? NSRegularExpression(pattern: #"\bpages?\s+(\d+)(?:\s*[-–to]+\s*(\d+))?"#) {
            let range = NSRange(lowered.startIndex..<lowered.endIndex, in: lowered)
            for match in regex.matches(in: lowered, range: range) {
                if let r1 = Range(match.range(at: 1), in: lowered), let start = Int(lowered[r1]) {
                    if let r2 = Range(match.range(at: 2), in: lowered), let end = Int(lowered[r2]), end >= start {
                        for n in start...min(end, document.pageCount) { explicitPages.insert(n) }
                    } else {
                        explicitPages.insert(start)
                    }
                }
            }
        }

        return document.pages
            .map { page -> (page: PDFPageInfo, score: Int) in
                var score = explicitPages.contains(page.number) ? 100 : 0
                if !tokens.isEmpty {
                    let haystack = (document.text(forPage: page.number) + "\n" + (ocr[page.number]?.text ?? "")).lowercased()
                    for token in tokens where haystack.contains(token) {
                        score += token.allSatisfy(\.isNumber) ? 5 : 2
                    }
                }
                return (page, score)
            }
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.page.number < rhs.page.number
            }
    }

    static func planUserPrompt(instruction: String,
                               document: PDFDocumentInfo,
                               ocr: [Int: OCRPageResult],
                               contextLength: Int = 32_768,
                               maxTokens: Int = 4_096,
                               attachedVisionPages: [Int] = []) -> String {
        let budget = characterBudget(contextLength: contextLength, maxTokens: maxTokens)
        var visionNote = ""
        if !attachedVisionPages.isEmpty {
            let list = attachedVisionPages.map(String.init).joined(separator: ", ")
            visionNote = "\nATTACHED PAGE IMAGES: Low-confidence scanned page(s) \(list) are attached in order for visual reading only; still return valid JSON operations.\n"
        }
        return """
        USER INSTRUCTION:
        \(instruction)
        \(visionNote)
        \(documentContext(document: document, ocr: ocr, instruction: instruction, characterBudget: budget))

        Produce the modification plan JSON now. Remember: only JSON, only registry operations, no paths, no code.
        """
    }

    static func analyzeUserPrompt(document: PDFDocumentInfo,
                                  ocr: [Int: OCRPageResult],
                                  contextLength: Int = 32_768,
                                  maxTokens: Int = 4_096) -> String {
        let budget = characterBudget(contextLength: contextLength, maxTokens: maxTokens)
        return """
        Analyze this PDF document concisely for the user. Cover document type, key extracted facts/totals \
        (only if visibly present), structural notes, and any caveats before editing.

        \(documentContext(document: document, ocr: ocr, characterBudget: budget))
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

    static func decodeRetryPrompt(original: String,
                                  previousResponse: String,
                                  reason: String) -> String {
        return """
        Your previous response could not be parsed as a valid modification plan JSON object.

        Problem: \(reason.prefix(400))

        Return ONLY a single raw JSON object (no markdown fences, no commentary, no thinking text) matching:
        {"schema_version":"1.0","summary":"...","operations":[{"id":"op-1","type":"..."}],"warnings":[],"validation_required":true,"requires_review":true}

        Previous response excerpt:
        \(previousResponse.prefix(1500))

        Original instruction:
        \(original.prefix(2000))
        """
    }
}
