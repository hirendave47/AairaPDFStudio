import CoreGraphics
import Foundation

enum PromptLibrary {
    static func systemPrompt(for document: PDFDocumentInfo? = nil,
                             instruction: String = "",
                             agentMode: Bool = false,
                             includeVisionTool: Bool = false,
                             includeCalcTool: Bool = false) -> String {
        let template = load("planner_system") ?? fallbackSystemPrompt
        let agentBlock: String
        if agentMode {
            var steps: [String] = [
                "1. Review the row-grouped document content below. If a page is truncated or you need cell coordinates, call `read_page`."
            ]
            if includeVisionTool {
                steps.append("2. If column alignment, handwriting, or layout is ambiguous on a scanned page, call `inspect_page_image`.")
            }
            let searchIndex = includeVisionTool ? 3 : 2
            steps.append("\(searchIndex). Before emitting `replace_text` or `remove_text` on repeated numbers/strings (or whenever you are unsure of the exact verbatim text or row), call `search_document` to get exact matched strings and `[x0, y0, x1, y1]` boxes.")
            if includeCalcTool {
                steps.append("\(searchIndex + 1). Whenever totals, subtotals, taxes (CGST/SGST/IGST/VAT), discounts, round-off, or amount-in-words must change, call `calculate_totals` (and `format_amount` for any extra worded figure) FIRST, inspect the returned formatted values, and use those exact strings in your `replace_text` operations.")
                steps.append("\(searchIndex + 2). Call `submit_plan` once ready. If `submit_plan` reports validation issues, inspect each error, fix the operation parameters, and call `submit_plan` again.")
            } else {
                steps.append("\(searchIndex + 1). Call `submit_plan` once ready. If `submit_plan` reports validation issues, fix them and call `submit_plan` again.")
            }
            agentBlock = """

            Agent workflow (you have interactive tools — work step by step before finalizing):
            \(steps.joined(separator: "\n"))
            You may batch independent read/search/calc tool calls in a single turn. Do not return prose instead of calling `submit_plan`.

            """
        } else {
            agentBlock = """

            Output format:
            Return a single raw JSON object (no markdown fences, no extra prose) matching:
            {"schema_version":"1.0","document_type":"invoice | report | letter | form | other","summary":"one sentence describing the change","operations":[{"id":"operation-001","type":"..."}],"warnings":[],"limitations":[],"notes":[],"validation_required":true,"requires_review":true}

            """
        }
        return template
            .replacingOccurrences(of: "{{AGENT_INSTRUCTIONS}}", with: agentBlock)
            .replacingOccurrences(of: "{{CATALOG}}",
                                  with: OperationCatalog.catalogPromptTable(for: document, instruction: instruction))
    }

    static func explainSystemPrompt() -> String {
        load("explain_system") ?? "Explain the PDF modification plan concisely and accurately."
    }

    static func analyzeSystemPrompt() -> String {
        """
        You are a careful local PDF analyst. Summarize the document structure, document type, \
        key dates/entities/totals visible in the provided text or OCR, any potential issues \
        (scanned pages, low-confidence OCR, missing text layers, mixed page sizes), \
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
    schema_version, summary, operations, warnings, limitations, notes, validation_required and requires_review.
    Use only registered operations and never write code, paths or guesses.
    {{AGENT_INSTRUCTIONS}}
    {{CATALOG}}
    """

    private static let fallbackContextLength = 32_768

    /// Computes a safe document-context character budget from the model's reported
    /// context window (falling back to 32k tokens when omitted by the backend).
    static func characterBudget(contextLength: Int? = nil) -> Int {
        let resolvedContext = (contextLength ?? 0) > 0 ? contextLength! : fallbackContextLength
        let overheadTokens = 3_200
        let responseHeadroom = min(8_192, max(2_048, resolvedContext / 8))
        let usableTokens = max(1_500, resolvedContext - responseHeadroom - overheadTokens)
        return min(24_000, max(4_500, usableTokens * 3))
    }

    // MARK: - Row-grouped OCR formatting

    struct OCRVisualRow: Sendable {
        let index: Int
        let label: String
        let cells: [OCRLine]
        let unionRect: CGRect

        func formatted(includeCoords: Bool = false) -> String {
            let parts = cells.map { cell -> String in
                let clean = cell.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard includeCoords else { return clean }
                let box = String(format: "[%.0f,%.0f,%.0f,%.0f]",
                                 cell.rect.minX, cell.rect.minY, cell.rect.maxX, cell.rect.maxY)
                return "\(clean) \(box)"
            }
            let separator = parts.count > 1 ? " | " : ""
            return "[\(label)] " + parts.joined(separator: separator)
        }
    }

    /// Clusters OCR lines sharing a vertical midpoint band into left-to-right visual rows so tables
    /// stay legible to the planner without wasting context on per-fragment floats.
    static func groupOCRLinesIntoRows(_ lines: [OCRLine], page: Int) -> [OCRVisualRow] {
        let nonEmpty = lines
            .filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { lhs, rhs in
                if abs(lhs.rect.midY - rhs.rect.midY) > 1.5 {
                    return lhs.rect.midY < rhs.rect.midY
                }
                return lhs.rect.minX < rhs.rect.minX
            }
        guard !nonEmpty.isEmpty else { return [] }

        var clusters: [(anchorY: Double, refHeight: Double, items: [OCRLine])] = []
        for line in nonEmpty {
            let midY = Double(line.rect.midY)
            let height = max(4.0, Double(line.rect.height))
            if var last = clusters.last {
                let tolerance = max(4.5, min(last.refHeight, height) * 0.55)
                if abs(midY - last.anchorY) <= tolerance {
                    let count = Double(last.items.count)
                    last.anchorY = (last.anchorY * count + midY) / (count + 1.0)
                    last.refHeight = (last.refHeight * count + height) / (count + 1.0)
                    last.items.append(line)
                    clusters[clusters.count - 1] = last
                    continue
                }
            }
            clusters.append((anchorY: midY, refHeight: height, items: [line]))
        }

        return clusters.enumerated().map { offset, cluster in
            let sortedCells = cluster.items.sorted { $0.rect.minX < $1.rect.minX }
            let union = sortedCells.reduce(CGRect.null) { $0.union($1.rect) }
            let label = String(format: "P%d-R%02d", page, offset + 1)
            return OCRVisualRow(index: offset + 1, label: label, cells: sortedCells, unionRect: union)
        }
    }

    static func formatFullPage(number: Int,
                               document: PDFDocumentInfo,
                               ocr: [Int: OCRPageResult],
                               includeCoords: Bool = false) -> String {
        guard let pageInfo = document.pages.first(where: { $0.number == number }) else {
            return "Page \(number) does not exist (document has \(document.pageCount) page(s))."
        }
        var lines: [String] = []
        var header = "Page \(pageInfo.number) of \(document.pageCount): \(pageInfo.classificationLabel), \(Int(pageInfo.width))×\(Int(pageInfo.height)) pt"
        if pageInfo.rotation != 0 { header += ", rotation \(pageInfo.rotation)°" }
        lines.append(header)

        let nativeText = document.text(forPage: number).trimmingCharacters(in: .whitespacesAndNewlines)
        if !nativeText.isEmpty {
            lines.append("--- Native text ---")
            lines.append(nativeText)
        }
        if let ocrResult = ocr[number], !ocrResult.lines.isEmpty {
            let conf = String(format: "%.2f", ocrResult.averageConfidence)
            lines.append("--- OCR rows (\(ocrResult.engineDisplayName), confidence \(conf)) ---")
            for row in groupOCRLinesIntoRows(ocrResult.lines, page: number) {
                lines.append(row.formatted(includeCoords: includeCoords))
            }
        }
        if lines.count == 1 {
            lines.append("(No extracted text or cached OCR available for this page.)")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Document context

    static func documentContext(document: PDFDocumentInfo,
                                ocr: [Int: OCRPageResult],
                                instruction: String = "",
                                characterBudget: Int = 12_000,
                                includeCoords: Bool = false) -> String {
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

        // Distribute the full character budget proportionally across pages (no low 3.2k hard cap
        // that silently drops invoice totals on high-context models) while prioritizing pages
        // explicitly referenced or sharing distinctive tokens with the instruction.
        let orderedPages = prioritizedPages(document: document, ocr: ocr, instruction: instruction)
        let pageCount = max(1, orderedPages.count)
        let totalBudget = max(1_200, characterBudget)
        let basePerPage = max(1_000, totalBudget / pageCount)

        var chunks: [Int: [String]] = [:]
        var remaining = totalBudget
        var omittedPages: [Int] = []

        for (idx, entry) in orderedPages.enumerated() {
            guard remaining > 160 else {
                omittedPages.append(entry.page.number)
                continue
            }
            let pagesLeft = max(1, orderedPages.count - idx)
            let fairShare = remaining / pagesLeft
            let allowance = entry.score > 0
                ? min(remaining, max(basePerPage * 2, fairShare))
                : min(remaining, max(basePerPage, fairShare))
            var section: [String] = []
            var used = 0

            let nativeText = document.text(forPage: entry.page.number)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !nativeText.isEmpty {
                let header = "--- Page \(entry.page.number) text ---"
                let notice = "\n[Page \(entry.page.number) text truncated; call read_page(page: \(entry.page.number)) for full content.]"
                let snippetLimit = max(80, allowance - header.count - notice.count - 8)
                let snippet = String(nativeText.prefix(snippetLimit))
                section.append(header)
                if snippet.count < nativeText.count {
                    section.append(snippet + "…" + notice)
                } else {
                    section.append(snippet)
                }
                used += header.count + (section.last?.count ?? 0)
            }

            if let ocrResult = ocr[entry.page.number], !ocrResult.lines.isEmpty, used + 80 < allowance {
                let conf = String(format: "%.2f", ocrResult.averageConfidence)
                let header = "--- Page \(entry.page.number) OCR rows (\(ocrResult.engineDisplayName), confidence \(conf)) ---"
                let notice = "[Page \(entry.page.number) OCR truncated; call read_page(page: \(entry.page.number)) for remaining rows.]"
                section.append(header)
                used += header.count
                let rows = groupOCRLinesIntoRows(ocrResult.lines, page: entry.page.number)
                var truncatedCount = 0
                for (rowIdx, row) in rows.enumerated() {
                    let rendered = row.formatted(includeCoords: includeCoords)
                    let reserve = (rowIdx < rows.count - 1) ? notice.count + 2 : 0
                    if used + rendered.count + 1 + reserve > allowance {
                        truncatedCount = rows.count - rowIdx
                        break
                    }
                    section.append(rendered)
                    used += rendered.count + 1
                }
                if truncatedCount > 0 {
                    let note = "[Page \(entry.page.number) OCR truncated (\(truncatedCount) row(s) omitted); call read_page(page: \(entry.page.number)) for full content.]"
                    section.append(note)
                    used += note.count + 1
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
            lines.append("[Context budget reached; call read_page to inspect omitted page(s): \(preview)]")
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
                               contextLength: Int? = nil,
                               attachedVisionPages: [Int] = [],
                               agentMode: Bool = false) -> String {
        let budget = characterBudget(contextLength: contextLength)
        var visionNote = ""
        if !attachedVisionPages.isEmpty {
            let list = attachedVisionPages.map(String.init).joined(separator: ", ")
            visionNote = "\nATTACHED PAGE IMAGES: Rendered image(s) for page(s) \(list) are attached in order for visual verification alongside the extracted text.\n"
        }
        let includeCoords = document.pageCount <= 6 && ocr.values.contains { !$0.lines.isEmpty }
        let closing: String
        if agentMode {
            closing = includeCoords
                ? "All [x0,y0,x1,y1] cell coordinates are already included above. Call `calculate_totals` / `format_amount` for any arithmetic, then call `submit_plan` directly (only call `search_document` or `read_page` if something is missing)."
                : "Use the available tools to inspect any repeated targets or compute totals deterministically, then call `submit_plan`."
        } else {
            closing = "Produce the complete modification plan as a single raw JSON object (only registry operations, no paths, no code)."
        }
        return """
        USER INSTRUCTION:
        \(instruction)
        \(visionNote)
        \(documentContext(document: document, ocr: ocr, instruction: instruction, characterBudget: budget, includeCoords: includeCoords))

        \(closing)
        """
    }

    static func analyzeUserPrompt(document: PDFDocumentInfo,
                                  ocr: [Int: OCRPageResult],
                                  contextLength: Int? = nil) -> String {
        let budget = characterBudget(contextLength: contextLength)
        return """
        Analyze this PDF document concisely for the user. Cover document type, key extracted facts/totals \
        (only if visibly present), structural notes, and any caveats before editing.

        \(documentContext(document: document, ocr: ocr, characterBudget: budget))
        """
    }

    /// Concise validation repair message used in multi-turn conversations where the original
    /// instruction and previous assistant reply are already present in earlier message slots.
    static func retryPrompt(original: String,
                            previousResponse: String,
                            issues: [PlanIssue],
                            includeContextEcho: Bool = false) -> String {
        let issueList = issues.prefix(12).map { "• \($0.message)" }.joined(separator: "\n")
        if includeContextEcho {
            return """
            Your previous plan has validation issues:

            \(issueList)

            Previous response:
            \(previousResponse.prefix(2000))

            Original instruction:
            \(original.prefix(1500))

            Fix every issue above and return the complete corrected plan as a single raw JSON object.
            """
        }
        return """
        Your previous plan has validation issues:

        \(issueList)

        Fix every issue above and return the complete corrected plan as a single raw JSON object (no markdown fences or commentary).
        """
    }

    static func decodeRetryPrompt(original: String,
                                  previousResponse: String,
                                  reason: String) -> String {
        return """
        Your previous response could not be parsed as a valid modification plan JSON object.

        Problem: \(reason.prefix(400))

        Return ONLY a single raw JSON object (no markdown fences or commentary) matching:
        {"schema_version":"1.0","summary":"...","operations":[{"id":"operation-001","type":"..."}],"warnings":[],"limitations":[],"notes":[],"validation_required":true,"requires_review":true}
        """
    }
}
