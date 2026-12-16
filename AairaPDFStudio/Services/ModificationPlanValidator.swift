import Foundation

enum ModificationPlanValidator {
    private static let pageOperations: Set<String> = [
        "remove_text", "redact_region", "replace_text", "add_text", "add_page_numbers",
        "add_watermark", "add_header_footer", "add_annotation", "rotate_pages",
        "delete_pages", "extract_pages", "crop_pages"
    ]

    private static let allowedCompressionLevels: Set<String> = [
        "lossless", "balanced", "screen", "ebook", "printer", "prepress"
    ]

    static func validate(_ plan: ModificationPlan,
                         document: PDFDocumentInfo,
                         ocrAvailable: Bool,
                         ocr: [Int: OCRPageResult] = [:],
                         allowUserPaths: Bool = false,
                         instruction: String = "",
                         alreadyCalculated: Bool = false) -> [PlanIssue] {
        var issues: [PlanIssue] = []

        if plan.operations.isEmpty {
            issues.append(.init(severity: .error, message: "The plan contains no operations.", operationID: nil))
        }
        if plan.operations.count > 60 {
            issues.append(.init(severity: .error, message: "The plan contains \(plan.operations.count) operations; the limit is 60.", operationID: nil))
        }

        var seenIDs = Set<String>()

        for operation in plan.operations {
            let id = operation.id
            if seenIDs.contains(id) {
                issues.append(.init(severity: .error, message: "Duplicate operation id “\(id)”.", operationID: id))
            }
            seenIDs.insert(id)

            if !operation.unknownKeys.isEmpty {
                let joined = operation.unknownKeys.joined(separator: ", ")
                issues.append(.init(
                    severity: .error,
                    message: "Operation “\(operation.type)” contains unsupported parameter(s): \(joined).",
                    operationID: id
                ))
            }

            guard let definition = OperationCatalog.definition(for: operation.type) else {
                issues.append(.init(
                    severity: .error,
                    message: "Unsupported operation type “\(operation.type)”. No code is executed for unknown operations.",
                    operationID: id
                ))
                continue
            }

            if let allowed = OperationCatalog.allowedFields(for: operation.type) {
                let disallowed = operation.disallowedEncodedFields(allowed: allowed)
                    .filter { $0 != "output" && $0 != "files" }
                if !disallowed.isEmpty {
                    let joined = disallowed.joined(separator: ", ")
                    let permitted = allowed
                        .subtracting(["output", "files"])
                        .sorted()
                        .joined(separator: ", ")
                    issues.append(.init(
                        severity: .error,
                        message: "Operation “\(operation.type)” contains unsupported parameter(s): \(joined). Allowed: \(permitted).",
                        operationID: id
                    ))
                }
            }

            issues.append(contentsOf: validateParameters(operation,
                                                         definition: definition,
                                                         document: document,
                                                         allowUserPaths: allowUserPaths))
            issues.append(contentsOf: validateSemantics(operation,
                                                        definition: definition,
                                                        document: document,
                                                        ocrAvailable: ocrAvailable,
                                                        ocr: ocr))
        }

        issues.append(contentsOf: detectCollidingReplacements(plan: plan, document: document, ocr: ocr))

        if plan.operations.contains(where: { $0.type == "remove_text" || $0.type == "redact_region" || $0.type == "delete_pages" }) {
            issues.append(.init(
                severity: .info,
                message: "The plan includes destructive edits. Review each targeted page before applying.",
                operationID: nil
            ))
        }

        let hasMutating = plan.operations.contains { OperationCatalog.definition(for: $0.type)?.mutating == true }
        if hasMutating && (document.signatures.signed || document.signatures.hasSignatureFields) {
            issues.append(.init(
                severity: .warning,
                message: "This document has digital signature(s). Applying mutating edits writes an unsigned modified copy and invalidates cryptographic signatures (the original signed PDF is preserved). Use generate_corrected_draft when a separate revision draft for fresh authorisation is needed.",
                operationID: nil
            ))
        }
        let hasContentOrFinancialEdit = plan.operations.contains {
            ["replace_text", "remove_text", "redact_region", "add_text", "recalculate_totals"].contains($0.type)
        }
        if hasContentOrFinancialEdit && document.signatures.hasVisualAuthorizationMarks {
            issues.append(.init(
                severity: .warning,
                message: "Visual authorization marks or stamps were detected. Do not reuse prior stamps to authorise materially changed amounts; issue a revision draft for fresh authorisation.",
                operationID: nil
            ))
        }

        let scannedPageSet = Set(document.pages.filter { $0.classification == "scanned" }.map(\.number))
        let touchesScannedReplace = plan.operations.contains { op in
            guard op.type == "replace_text" else { return false }
            return targetPages(op, pageCount: document.pageCount).contains { scannedPageSet.contains($0) }
        }
        if touchesScannedReplace {
            issues.append(.init(
                severity: .info,
                message: "Replacing text on scanned pages erases matched pixels with the sampled background colour and draws standard PDF text. Check alignment and styling in Compare mode before exporting.",
                operationID: nil
            ))
        }

        if !alreadyCalculated && missingDeterministicCalculation(plan: plan, instruction: instruction) {
            issues.append(.init(
                severity: .warning,
                message: "Your instruction asks to recalculate prices, taxes, or totals, but the plan omits recalculate_totals. Double-check any numbers because model arithmetic can be inaccurate.",
                operationID: nil
            ))
        }
        return issues
    }

    /// Returns true when the user instruction clearly asks for price, tax, or total recalculation
    /// while the proposed plan does not include a deterministic `recalculate_totals` step.
    static func missingDeterministicCalculation(plan: ModificationPlan, instruction: String) -> Bool {
        let trimmed = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if plan.operations.contains(where: { $0.type == "recalculate_totals" }) {
            return false
        }
        let lowered = trimmed.lowercased()
        func matches(_ pattern: String) -> Bool {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                return false
            }
            let range = NSRange(lowered.startIndex..<lowered.endIndex, in: lowered)
            return regex.firstMatch(in: lowered, range: range) != nil
        }

        // Allow explicit single literal string swaps (e.g. Replace "Total: 100" with "Total: 200").
        if matches(#"^\s*(replace|change)\s+["“'‘][^"”'’]+["”'’]\s+(to|with)\s+["“'‘][^"”'’]+["”'’]\s*(on\s+(page\s+\d+|all\s+pages))?\.?\s*$"#) {
            return false
        }

        let strongRecalc = #"\b(recalculate|recompute|re-calculate|re-compute|calculate\s+(the\s+)?(new\s+|updated\s+)?(total|totals|subtotal|tax|taxes|gst|cgst|sgst|igst|vat|amount)|according\s+to\s+(the\s+)?new\s+price)"#
        if matches(strongRecalc) {
            return true
        }

        if matches(#"\b(watermark|header|footer|stamp|bookmark|metadata|highlight|underline)\b"#)
            && !matches(#"\b(subtotal|sub-total|grand\s+total|final\s+price)\b"#) {
            return false
        }

        if matches(#"\b(add|apply|update|adjust|change|revis\w*|comput\w*|includ\w*|with)\s+(both\s+|all\s+|the\s+|updated\s+|new\s+)?(\d+(?:\.\d+)?%\s+)?(gst|cgst|sgst|igst|vat|sales\s+tax)\b"#) {
            return true
        }
        if matches(#"\b(gst|cgst|sgst|igst|vat)\b"#)
            && matches(#"\b(price|prices|rate|rates|subtotal|grand\s+total|final\s+price|final\s+amount|total)\b"#)
            && matches(#"\b(update|adjust|change|revis\w*|new|after|add|apply)\b"#) {
            return true
        }
        if matches(#"\b(subtotal|sub-total|grand\s+total|final\s+price|final\s+amount|net\s+total|taxable\s+value)\b"#)
            && matches(#"\b(update|adjust|change|revis\w*|sum|total\s+up|add\s+up|new\s+price|also)\b"#) {
            return true
        }
        return false
    }

    private static func validateParameters(_ operation: PlanOperation,
                                           definition: OperationDefinition,
                                           document: PDFDocumentInfo,
                                           allowUserPaths: Bool) -> [PlanIssue] {
        var issues: [PlanIssue] = []
        let id = operation.id

        for parameter in definition.parameters where parameter.required {
            if !hasValue(parameter.name, operation: operation) {
                issues.append(.init(
                    severity: .error,
                    message: "Operation “\(definition.title)” is missing required parameter “\(parameter.name)”.",
                    operationID: id
                ))
            }
        }

        if pageOperations.contains(operation.type), operation.page == nil, operation.pages == nil {
            issues.append(.init(
                severity: .error,
                message: "Operation “\(definition.title)” must specify a page or pages.",
                operationID: id
            ))
        }

        let resolved = resolvePages(operation, pageCount: document.pageCount)
        if !resolved.malformed.isEmpty {
            issues.append(.init(
                severity: .error,
                message: "Malformed page selection: \(resolved.malformed.joined(separator: ", ")).",
                operationID: id
            ))
        }
        if !resolved.outOfRange.isEmpty {
            issues.append(.init(
                severity: .error,
                message: "Page number(s) out of range for this \(document.pageCount)-page document: \(resolved.outOfRange.map(String.init).joined(separator: ", ")).",
                operationID: id
            ))
        }
        let pages = resolved.valid
        if pageOperations.contains(operation.type),
           pages.isEmpty,
           resolved.malformed.isEmpty,
           resolved.outOfRange.isEmpty,
           operation.page != nil || operation.pages != nil {
            issues.append(.init(
                severity: .error,
                message: "The selected page range did not match any pages in this \(document.pageCount)-page document.",
                operationID: id
            ))
        }

        if operation.type == "delete_pages",
           document.pageCount > 0,
           Set(pages).count >= document.pageCount {
            issues.append(.init(
                severity: .error,
                message: "Cannot delete every page of the document; at least one page must remain.",
                operationID: id
            ))
        }

        if let angle = operation.angle, angle % 90 != 0 {
            issues.append(.init(
                severity: .error,
                message: "Rotation must be a multiple of 90 degrees (received \(angle)).",
                operationID: id
            ))
        }

        if let opacity = operation.opacity, (opacity < 0 || opacity > 1) {
            issues.append(.init(
                severity: .error,
                message: "Opacity must be between 0 and 1 (received \(opacity)).",
                operationID: id
            ))
        }

        if let fontSize = operation.fontSize, (!fontSize.isFinite || fontSize <= 0 || fontSize > 144) {
            issues.append(.init(
                severity: .error,
                message: "font_size must be between 0 and 144 pt (received \(fontSize)).",
                operationID: id
            ))
        }

        if let bbox = operation.bbox {
            issues.append(contentsOf: validateRect(bbox, label: "Bounding box", pages: pages, document: document, operationID: id))
        }

        if let box = operation.box {
            issues.append(contentsOf: validateRect(box, label: "Crop box", pages: pages, document: document, operationID: id))
        }

        if operation.type == "crop_pages", let margin = operation.margin {
            if margin < 0 {
                issues.append(.init(severity: .error, message: "Crop margin must be zero or positive.", operationID: id))
            } else if let firstPage = document.pages.first(where: { $0.number == pages.first }),
                      margin * 2 >= min(firstPage.width, firstPage.height) {
                issues.append(.init(
                    severity: .error,
                    message: "Crop margin (\(Int(margin)) pt) is too large for page \(firstPage.number) (\(Int(firstPage.width))×\(Int(firstPage.height)) pt).",
                    operationID: id
                ))
            }
        }

        if let order = operation.order {
            let expected = Set(1...max(1, document.pageCount))
            if Set(order) != expected || order.count != document.pageCount {
                issues.append(.init(
                    severity: .error,
                    message: "Reordering must list each of the \(document.pageCount) pages exactly once.",
                    operationID: id
                ))
            }
        }

        if let match = operation.match {
            if !["exact", "contains", "regex"].contains(match) {
                issues.append(.init(
                    severity: .error,
                    message: "Unsupported match mode “\(match)”. Expected exact, contains, or regex.",
                    operationID: id
                ))
            } else if match == "regex", let pattern = operation.targetText, !pattern.isEmpty {
                if (try? NSRegularExpression(pattern: pattern)) == nil {
                    issues.append(.init(
                        severity: .error,
                        message: "Invalid regular expression in target_text: “\(pattern)”.",
                        operationID: id
                    ))
                }
            }
        }

        if operation.type == "split_document", let every = operation.every, every < 1 {
            issues.append(.init(severity: .error, message: "split_document “every” must be at least 1.", operationID: id))
        }

        if operation.type == "compress" {
            if let level = operation.level?.lowercased(), !allowedCompressionLevels.contains(level) {
                issues.append(.init(
                    severity: .error,
                    message: "Unsupported compression level “\(level)”.",
                    operationID: id
                ))
            }
            if let quality = operation.imageQuality, !(10...100).contains(quality) {
                issues.append(.init(
                    severity: .error,
                    message: "image_quality must be between 10 and 100 (received \(quality)).",
                    operationID: id
                ))
            }
        }

        if operation.type == "convert_amount_to_words",
           let system = operation.system?.lowercased(),
           !["indian", "international"].contains(system) {
            issues.append(.init(
                severity: .error,
                message: "Unsupported numbering system “\(system)”. Expected indian or international.",
                operationID: id
            ))
        }

        if let output = operation.output, !output.isEmpty {
            issues.append(.init(
                severity: .error,
                message: "Plans may not choose filesystem paths. The app assigns outputs inside its private workspace.",
                operationID: id
            ))
        }

        if !allowUserPaths {
            if operation.type == "merge_documents" || !(operation.files ?? []).isEmpty {
                issues.append(.init(
                    severity: .error,
                    message: "Merging external files is not permitted from an AI plan; use the Merge PDFs control instead.",
                    operationID: id
                ))
            }
        }
        return issues
    }

    private static func validateRect(_ rect: [Double],
                                     label: String,
                                     pages: [Int],
                                     document: PDFDocumentInfo,
                                     operationID: String) -> [PlanIssue] {
        guard rect.count == 4 else {
            return [.init(severity: .error, message: "\(label) needs four coordinates [x0, y0, x1, y1].", operationID: operationID)]
        }
        guard rect[2] > rect[0] && rect[3] > rect[1] else {
            return [.init(severity: .error, message: "\(label) has no area: \(rect).", operationID: operationID)]
        }
        if let page = document.pages.first(where: { $0.number == pages.first }) {
            let tolerance = 2.0
            if rect[0] < -tolerance || rect[1] < -tolerance
                || rect[2] > page.width + tolerance || rect[3] > page.height + tolerance {
                return [.init(
                    severity: .warning,
                    message: "\(label) extends beyond page \(page.number) (\(Int(page.width))×\(Int(page.height)) pt).",
                    operationID: operationID
                )]
            }
        }
        return []
    }

    private static func validateSemantics(_ operation: PlanOperation,
                                          definition: OperationDefinition,
                                          document: PDFDocumentInfo,
                                          ocrAvailable: Bool,
                                          ocr: [Int: OCRPageResult]) -> [PlanIssue] {
        var issues: [PlanIssue] = []
        let id = operation.id
        let pages = targetPages(operation, pageCount: document.pageCount)

        if definition.requiresTextLayer {
            let scannedPages = document.pages.filter { pages.contains($0.number) && $0.classification == "scanned" }
            if !scannedPages.isEmpty {
                issues.append(.init(
                    severity: .error,
                    message: "“\(definition.title)” needs a text layer; pages \(scannedPages.map(\.number)) are scanned images. Use remove_text plus add_text instead.",
                    operationID: id
                ))
            }
        }

        // Flag low-confidence OCR on targeted scanned pages before applying edits.
        let lowConfidencePages = pages.filter { number in
            guard let pageInfo = document.pages.first(where: { $0.number == number }),
                  !pageInfo.hasText,
                  let result = ocr[number] else { return false }
            return result.isLowConfidence
        }
        if definition.mutating && !lowConfidencePages.isEmpty {
            let list = lowConfidencePages.map(String.init).joined(separator: ", ")
            issues.append(.init(
                severity: .warning,
                message: "OCR confidence is low on scanned page(s) \(list). Verify the targeted regions carefully before applying.",
                operationID: id
            ))
        }

        if operation.type == "remove_text" {
            let target = operation.targetText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if target.count < 2 {
                issues.append(.init(severity: .error, message: "The text to remove is empty or too short.", operationID: id))
            } else {
                issues.append(contentsOf: checkTextMatches(target: target,
                                                           matchMode: operation.match ?? "exact",
                                                           pages: pages,
                                                           document: document,
                                                           ocr: ocr,
                                                           isAllPages: operation.pages == .string("all"),
                                                           operationID: id))
            }
            let missing = document.pages.filter { pages.contains($0.number) && !$0.hasText }
            if !missing.isEmpty && !ocrAvailable {
                issues.append(.init(
                    severity: .warning,
                    message: "Pages \(missing.map(\.number)) have no text layer and OCR is unavailable; the text may not be located.",
                    operationID: id
                ))
            }
        }

        if operation.type == "replace_text" {
            if (operation.replacementText ?? "").isEmpty {
                issues.append(.init(severity: .warning, message: "Replacement text is empty; use remove_text instead.", operationID: id))
            }
            let target = operation.targetText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !target.isEmpty {
                issues.append(contentsOf: checkTextMatches(target: target,
                                                           matchMode: operation.match ?? "exact",
                                                           bbox: operation.bbox,
                                                           pages: pages,
                                                           document: document,
                                                           ocr: ocr,
                                                           isAllPages: operation.pages == .string("all"),
                                                           operationID: id))
            }
            let missingOCR = document.pages.filter { pageInfo in
                guard pages.contains(pageInfo.number), !pageInfo.hasText else { return false }
                return ocr[pageInfo.number]?.lines.isEmpty ?? true
            }
            if !missingOCR.isEmpty && !ocrAvailable {
                issues.append(.init(
                    severity: .warning,
                    message: "Pages \(missingOCR.map(\.number)) have no text layer and no OCR is available; replace_text may not locate the target text.",
                    operationID: id
                ))
            }
        }

        if operation.type == "run_ocr" {
            let highConfCached = pages.filter { number in
                guard let result = ocr[number], !result.lines.isEmpty else { return false }
                return result.averageConfidence >= 0.75
            }
            if !highConfCached.isEmpty {
                let list = highConfCached.map(String.init).joined(separator: ", ")
                issues.append(.init(
                    severity: .warning,
                    message: "High-confidence OCR is already cached for page(s) \(list). Uncheck run_ocr unless you specifically need a Tesseract JSON export.",
                    operationID: id
                ))
            }
        }

        if operation.type == "fill_form" && document.formFields.isEmpty {
            issues.append(.init(
                severity: .warning,
                message: "This document has no editable form fields, so fill_form will not change anything.",
                operationID: id
            ))
        }

        if operation.type == "recalculate_totals" && operation.calculation == nil {
            issues.append(.init(
                severity: .error,
                message: "recalculate_totals requires a “calculation” object with line items.",
                operationID: id
            ))
        }

        return issues
    }

    private static func detectCollidingReplacements(plan: ModificationPlan,
                                                    document: PDFDocumentInfo,
                                                    ocr: [Int: OCRPageResult]) -> [PlanIssue] {
        struct Entry {
            let opID: String
            let replacement: String
            let hasBBox: Bool
        }
        var byPageAndTarget: [String: [Entry]] = [:]
        var keyMeta: [String: (page: Int, target: String)] = [:]

        for op in plan.operations where op.type == "replace_text" {
            let target = op.targetText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !target.isEmpty else { continue }
            let hasBBox = (op.bbox?.count == 4)
            let replacement = op.replacementText ?? ""
            for page in targetPages(op, pageCount: document.pageCount) {
                let key = "\(page)::\(target.lowercased())"
                keyMeta[key] = (page, target)
                byPageAndTarget[key, default: []].append(
                    Entry(opID: op.id, replacement: replacement, hasBBox: hasBBox)
                )
            }
        }

        var issues: [PlanIssue] = []
        for (key, entries) in byPageAndTarget where entries.count > 1 {
            let distinctReplacements = Set(entries.map(\.replacement))
            let unboxed = entries.filter { !$0.hasBBox }
            guard distinctReplacements.count > 1, !unboxed.isEmpty, let meta = keyMeta[key] else { continue }

            var candidateHint = ""
            if let ocrPage = ocr[meta.page] {
                let rects = PlanHighlightResolver.matchRects(target: meta.target, in: ocrPage, mode: "exact", preferSpan: true)
                let rows = PromptLibrary.groupOCRLinesIntoRows(ocrPage.lines, page: meta.page)
                if !rects.isEmpty {
                    let formatted = rects.prefix(6).map { rect in
                        let box = "[\(Int(rect.minX.rounded())),\(Int(rect.minY.rounded())),\(Int(rect.maxX.rounded())),\(Int(rect.maxY.rounded()))]"
                        let rowLabel = rows.min { abs($0.unionRect.midY - rect.midY) < abs($1.unionRect.midY - rect.midY) }?.label ?? ""
                        return rowLabel.isEmpty ? box : "\(box) (\(rowLabel))"
                    }.joined(separator: ", ")
                    candidateHint = " Candidate bboxes on page \(meta.page): \(formatted)."
                }
            }
            for entry in unboxed {
                issues.append(.init(
                    severity: .error,
                    message: "Multiple replace_text operations target “\(meta.target)” on page \(meta.page) with different replacements, so bbox is required to avoid overwriting.\(candidateHint)",
                    operationID: entry.opID
                ))
            }
        }
        return issues
    }

    private static func checkTextMatches(target: String,
                                         matchMode: String,
                                         bbox: [Double]? = nil,
                                         pages: [Int],
                                         document: PDFDocumentInfo,
                                         ocr: [Int: OCRPageResult],
                                         isAllPages: Bool,
                                         operationID: String) -> [PlanIssue] {
        guard !pages.isEmpty else { return [] }
        if let bbox, bbox.count == 4 {
            let exactBox = CGRect(x: bbox[0], y: bbox[1], width: max(1, bbox[2] - bbox[0]), height: max(1, bbox[3] - bbox[1]))
            let centerClip = exactBox.insetBy(dx: -2, dy: -1)
            let looseClip = exactBox.insetBy(dx: -4, dy: -4)
            var scopedHits = 0
            var hasNormalizedMatchInBox = false
            var ocrTextInBox: String?
            let isNumeric = target.rangeOfCharacter(from: .decimalDigits) != nil
            func normOCR(_ s: String) -> String {
                var out = s.lowercased()
                    .replacingOccurrences(of: ",", with: "")
                    .replacingOccurrences(of: " ", with: "")
                if isNumeric {
                    out = out.replacingOccurrences(of: ".", with: "")
                        .replacingOccurrences(of: "o", with: "0")
                        .replacingOccurrences(of: "i", with: "1")
                        .replacingOccurrences(of: "l", with: "1")
                        .replacingOccurrences(of: "s", with: "5")
                        .replacingOccurrences(of: "b", with: "8")
                }
                return out
            }
            let normTarget = normOCR(target)
            var candidateHints: [String] = []

            for pageNumber in pages {
                if let ocrPage = ocr[pageNumber] {
                    let rects = PlanHighlightResolver.matchRects(target: target, in: ocrPage, mode: matchMode, preferSpan: true)
                    let centerMatches = rects.filter { centerClip.contains(CGPoint(x: $0.midX, y: $0.midY)) }
                    let matchedInBox = centerMatches.isEmpty ? rects.filter { $0.intersects(looseClip) } : centerMatches
                    scopedHits += matchedInBox.count
                    if !normTarget.isEmpty {
                        for line in ocrPage.lines where line.rect.intersects(looseClip) {
                            if centerClip.contains(CGPoint(x: line.rect.midX, y: line.rect.midY)) {
                                if ocrTextInBox == nil { ocrTextInBox = line.text }
                                if normOCR(line.text).contains(normTarget) {
                                    hasNormalizedMatchInBox = true
                                    break
                                }
                            }
                            for word in line.words where centerClip.contains(CGPoint(x: word.rect.midX, y: word.rect.midY)) {
                                if ocrTextInBox == nil { ocrTextInBox = word.text }
                                if normOCR(word.text).contains(normTarget) {
                                    hasNormalizedMatchInBox = true
                                    break
                                }
                            }
                            if hasNormalizedMatchInBox { break }
                        }
                    }
                    if scopedHits == 0 && !hasNormalizedMatchInBox && !rects.isEmpty {
                        let rows = PromptLibrary.groupOCRLinesIntoRows(ocrPage.lines, page: pageNumber)
                        let formatted = rects.prefix(4).map { r in
                            let b = "[\(Int(r.minX.rounded())),\(Int(r.minY.rounded())),\(Int(r.maxX.rounded())),\(Int(r.maxY.rounded()))]"
                            let label = rows.min { abs($0.unionRect.midY - r.midY) < abs($1.unionRect.midY - r.midY) }?.label ?? ""
                            return label.isEmpty ? b : "\(b) (\(label))"
                        }.joined(separator: ", ")
                        candidateHints.append("Page \(pageNumber) actual matches: \(formatted)")
                    }
                }
            }
            if scopedHits > 1 && !isAllPages {
                var rowHint = ""
                if let firstPage = pages.first, let ocrPage = ocr[firstPage] {
                    let rects = PlanHighlightResolver.matchRects(target: target, in: ocrPage, mode: matchMode, preferSpan: true)
                        .filter { $0.intersects(looseClip) }
                    let rows = PromptLibrary.groupOCRLinesIntoRows(ocrPage.lines, page: firstPage)
                    let formatted = rects.prefix(4).map { r in
                        let b = "[\(Int(r.minX.rounded())),\(Int(r.minY.rounded())),\(Int(r.maxX.rounded())),\(Int(r.maxY.rounded()))]"
                        let label = rows.min { abs($0.unionRect.midY - r.midY) < abs($1.unionRect.midY - r.midY) }?.label ?? ""
                        return label.isEmpty ? b : "\(b) (\(label))"
                    }.joined(separator: ", ")
                    if !formatted.isEmpty {
                        rowHint = " Narrow bbox to a single row: \(formatted)."
                    }
                }
                return [.init(
                    severity: .error,
                    message: "Target text “\(target)” matched \(scopedHits) occurrences inside the specified bbox.\(rowHint)",
                    operationID: operationID
                )]
            }
            if scopedHits == 0 && !hasNormalizedMatchInBox {
                let hasNative = pages.contains { countOccurrences(of: target, in: document.text(forPage: $0), mode: matchMode) > 0 }
                if !hasNative {
                    if let foundInBox = ocrTextInBox, !foundInBox.isEmpty {
                        return [.init(
                            severity: .warning,
                            message: "Target text “\(target)” was not matched verbatim inside bbox (OCR read “\(foundInBox)”); engine will use bbox-scoped OCR fallback.",
                            operationID: operationID
                        )]
                    }
                    let hint = candidateHints.isEmpty ? "" : " \(candidateHints.joined(separator: "; "))."
                    return [.init(
                        severity: .error,
                        message: "Target text “\(target)” was not found inside the specified bbox on the selected page(s).\(hint)",
                        operationID: operationID
                    )]
                }
            }
            return []
        }

        var inspectedCount = 0
        var totalHits = 0
        var matchedPages: [Int] = []

        for pageNumber in pages {
            let native = document.text(forPage: pageNumber)
            let ocrText = ocr[pageNumber]?.text ?? ""
            let combined = (native + "\n" + ocrText).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !combined.isEmpty else { continue }
            inspectedCount += 1
            let hits = countOccurrences(of: target, in: combined, mode: matchMode)
            if hits > 0 {
                totalHits += hits
                matchedPages.append(pageNumber)
            }
        }

        // Only warn about zero matches when every targeted page actually had extracted/OCR text available.
        if inspectedCount == pages.count && totalHits == 0 {
            return [.init(
                severity: .warning,
                message: "Target text “\(target)” was not found in the inspected text or OCR for the selected page(s).",
                operationID: operationID
            )]
        }
        if totalHits > 1 && !isAllPages {
            let pageList = matchedPages.map(String.init).joined(separator: ", ")
            return [.init(
                severity: .warning,
                message: "Target text “\(target)” matched \(totalHits) occurrences (page(s) \(pageList)). Confirm all occurrences should be edited.",
                operationID: operationID
            )]
        }
        return []
    }

    private static func countOccurrences(of target: String, in text: String, mode: String) -> Int {
        if mode == "regex" {
            guard let regex = try? NSRegularExpression(pattern: target, options: [.caseInsensitive]) else { return 0 }
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            return regex.numberOfMatches(in: text, range: range)
        }
        let haystack = text.lowercased()
        let needle = target.lowercased()
        guard !needle.isEmpty else { return 0 }
        var count = 0
        var searchStart = haystack.startIndex
        while let found = haystack.range(of: needle, range: searchStart..<haystack.endIndex) {
            count += 1
            searchStart = found.upperBound
        }
        return count
    }

    private static func hasValue(_ name: String, operation: PlanOperation) -> Bool {
        switch name {
        case "pages": return operation.pages != nil || operation.page != nil
        case "page": return operation.page != nil || operation.pages != nil
        case "target_text": return !(operation.targetText ?? "").isEmpty
        case "replacement_text": return operation.replacementText != nil
        case "text": return !(operation.text ?? "").isEmpty
        case "bbox": return operation.bbox?.count == 4
        case "angle": return operation.angle != nil
        case "order": return !(operation.order ?? []).isEmpty
        case "fields": return !(operation.fields ?? [:]).isEmpty
        case "files": return !(operation.files ?? []).isEmpty
        case "calculation": return operation.calculation != nil
        case "amount": return operation.amount != nil
        default: return true
        }
    }

    static func resolvePages(_ operation: PlanOperation,
                             pageCount: Int) -> (valid: [Int], outOfRange: [Int], malformed: [String]) {
        if let pages = operation.pages {
            return pages.resolve(pageCount: pageCount)
        }
        if let page = operation.page {
            return PageSpec.single(page).resolve(pageCount: pageCount)
        }
        guard pageCount > 0 else { return ([], [], []) }
        return (Array(1...pageCount), [], [])
    }

    static func targetPages(_ operation: PlanOperation, pageCount: Int) -> [Int] {
        resolvePages(operation, pageCount: pageCount).valid
    }
}
