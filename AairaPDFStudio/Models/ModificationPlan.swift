import CoreGraphics
import Foundation
import PDFKit

private struct DynamicCodingKey: CodingKey {
    var stringValue: String
    var intValue: Int?
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { self.intValue = intValue; self.stringValue = String(intValue) }
}

struct ModificationPlan: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var schemaVersion: String = "1.0"
    var documentType: String?
    var summary: String
    var operations: [PlanOperation]
    var warnings: [String] = []
    var limitations: [String] = []
    var notes: [String] = []
    var validationRequired: Bool = true
    var requiresReview: Bool = true

    enum CodingKeys: String, CodingKey {
        case schemaVersion, documentType, summary, operations, warnings, limitations, notes, validationRequired, requiresReview
    }

    init(summary: String, operations: [PlanOperation], documentType: String? = nil,
         warnings: [String] = [], limitations: [String] = [], notes: [String] = [],
         validationRequired: Bool = true, requiresReview: Bool = true) {
        self.summary = summary
        self.operations = operations
        self.documentType = documentType
        self.warnings = warnings
        self.limitations = limitations
        self.notes = notes
        self.validationRequired = validationRequired
        self.requiresReview = requiresReview
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decodeLossyStringIfPresent(forKey: .schemaVersion) ?? "1.0"
        documentType = try container.decodeLossyStringIfPresent(forKey: .documentType)
        summary = try container.decodeLossyStringIfPresent(forKey: .summary) ?? "Proposed changes"
        // Require a valid operations array rather than silently substituting [].
        operations = try container.decode([PlanOperation].self, forKey: .operations)
        warnings = try container.decodeLossyStringListIfPresent(forKey: .warnings) ?? []
        limitations = try container.decodeLossyStringListIfPresent(forKey: .limitations) ?? []
        notes = try container.decodeLossyStringListIfPresent(forKey: .notes) ?? []
        let decodedValidation = try container.decodeLossyBoolIfPresent(forKey: .validationRequired)
        let decodedReview = try container.decodeLossyBoolIfPresent(forKey: .requiresReview)
        validationRequired = decodedValidation ?? decodedReview ?? true
        requiresReview = decodedReview ?? decodedValidation ?? true
    }
}

struct PlanOperation: Codable, Identifiable, Equatable, Sendable {
    var id: String
    var type: String
    var page: Int?
    var pages: PageSpec?
    var targetText: String?
    var replacementText: String?
    var match: String?
    var padding: Double?
    var fill: String?
    var pixelRedaction: Bool?
    var text: String?
    var textColor: String?
    var align: Double?
    var bbox: [Double]?
    var position: String?
    var angle: Int?
    var opacity: Double?
    var rotation: Double?
    var font: String?
    var fontSize: Double?
    var color: String?
    var header: String?
    var footer: String?
    var start: Int?
    var format: String?
    var skipFirstPage: Bool?
    var order: [Int]?
    var parts: [JSONValue]?
    var every: Int?
    var margin: Double?
    var box: [Double]?
    var fields: [String: String]?
    var flatten: Bool?
    var title: String?
    var subtitle: String?
    var author: String?
    var subject: String?
    var keywords: String?
    var creator: String?
    var producer: String?
    var files: [String]?
    var output: String?
    var level: String?
    var imageQuality: Int?
    var language: String?
    var dpi: Int?
    var preprocess: JSONValue?
    var note: String?
    var notes: String?
    var annotation: String?
    var requiresReview: Bool?
    var rationale: String?
    var calculation: JSONValue?
    var amount: JSONValue?
    var currency: String?
    var system: String?
    var items: [JSONValue]?
    var lines: [JSONValue]?
    var taxMode: String?
    var rounding: String?
    var roundingMode: String?
    var roundOff: JSONValue?
    var roundTo: JSONValue?
    var expectedTotal: JSONValue?
    var ocrLanguage: String?

    /// Populated when the model emits unsupported non-null fields; rejected by validation.
    var unknownKeys: [String] = []

    enum CodingKeys: String, CodingKey, CaseIterable {
        case id, type, page, pages, targetText, replacementText, match, padding, fill, pixelRedaction,
             text, textColor, align, bbox, position, angle, opacity, rotation, font, fontSize, color,
             header, footer, start, format, skipFirstPage, order, parts, every, margin, box, fields,
             flatten, title, subtitle, author, subject, keywords, creator, producer, files, output,
             level, imageQuality, language, dpi, preprocess, note, notes, annotation, requiresReview,
             rationale, calculation, amount, currency, system, items, lines, taxMode, rounding,
             roundingMode, roundOff, roundTo, expectedTotal, ocrLanguage
    }

    private static let knownKeyNames: Set<String> = Set(CodingKeys.allCases.map(\.rawValue))

    init(id: String, type: String) {
        self.id = id
        self.type = type
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawID = try container.decodeLossyStringIfPresent(forKey: .id)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        id = (rawID?.isEmpty == false ? rawID! : UUID().uuidString)
        type = try container.decode(String.self, forKey: .type)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // The prompt catalog exposes `page` as a PageSpec for `replace_text`, matching Python's
        // `resolve_pages`. Fold string ranges or arrays into `pages` instead of failing decode.
        var decodedPages = try container.decodeIfPresent(PageSpec.self, forKey: .pages)
        var decodedPage: Int?
        if let pageSpec = try container.decodeIfPresent(PageSpec.self, forKey: .page) {
            switch pageSpec {
            case .single(let number):
                decodedPage = number
            case .string(let text):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if let number = Int(trimmed) {
                    decodedPage = number
                } else if decodedPages == nil, !trimmed.isEmpty {
                    decodedPages = .string(text)
                }
            case .list:
                if decodedPages == nil {
                    decodedPages = pageSpec
                }
            }
        }
        page = decodedPage
        pages = decodedPages

        targetText = try container.decodeLossyStringIfPresent(forKey: .targetText)
        replacementText = try container.decodeLossyStringIfPresent(forKey: .replacementText)
        match = try container.decodeLossyStringIfPresent(forKey: .match)
        padding = try container.decodeLossyDoubleIfPresent(forKey: .padding)
        fill = try container.decodeLossyStringIfPresent(forKey: .fill)
        pixelRedaction = try container.decodeLossyBoolIfPresent(forKey: .pixelRedaction)
        text = try container.decodeLossyStringIfPresent(forKey: .text)
        textColor = try container.decodeLossyStringIfPresent(forKey: .textColor)
        align = try container.decodeAlignIfPresent(forKey: .align)
        bbox = try container.decodeRectIfPresent(forKey: .bbox)
        position = try container.decodeLossyStringIfPresent(forKey: .position)
        angle = try container.decodeLossyIntIfPresent(forKey: .angle)
        opacity = try container.decodeLossyDoubleIfPresent(forKey: .opacity)
        rotation = try container.decodeLossyDoubleIfPresent(forKey: .rotation)
        font = try container.decodeLossyStringIfPresent(forKey: .font)
        fontSize = try container.decodeLossyDoubleIfPresent(forKey: .fontSize)
        color = try container.decodeLossyStringIfPresent(forKey: .color)
        header = try container.decodeLossyStringIfPresent(forKey: .header)
        footer = try container.decodeLossyStringIfPresent(forKey: .footer)
        start = try container.decodeLossyIntIfPresent(forKey: .start)
        format = try container.decodeLossyStringIfPresent(forKey: .format)
        skipFirstPage = try container.decodeLossyBoolIfPresent(forKey: .skipFirstPage)
        order = try container.decodeIntArrayIfPresent(forKey: .order)
        parts = try container.decodeIfPresent([JSONValue].self, forKey: .parts)
        every = try container.decodeLossyIntIfPresent(forKey: .every)
        margin = try container.decodeLossyDoubleIfPresent(forKey: .margin)
        box = try container.decodeRectIfPresent(forKey: .box)
        if let dict = try? container.decode([String: JSONValue].self, forKey: .fields) {
            fields = dict.mapValues(\.displayString)
        } else {
            fields = try container.decodeIfPresent([String: String].self, forKey: .fields)
        }
        flatten = try container.decodeLossyBoolIfPresent(forKey: .flatten)
        title = try container.decodeLossyStringIfPresent(forKey: .title)
        subtitle = try container.decodeLossyStringIfPresent(forKey: .subtitle)
        author = try container.decodeLossyStringIfPresent(forKey: .author)
        subject = try container.decodeLossyStringIfPresent(forKey: .subject)
        if let list = try? container.decode([String].self, forKey: .keywords) {
            keywords = list.joined(separator: ", ")
        } else {
            keywords = try container.decodeLossyStringIfPresent(forKey: .keywords)
        }
        creator = try container.decodeLossyStringIfPresent(forKey: .creator)
        producer = try container.decodeLossyStringIfPresent(forKey: .producer)
        files = try container.decodeIfPresent([String].self, forKey: .files)
        output = try container.decodeLossyStringIfPresent(forKey: .output)
        level = try container.decodeLossyStringIfPresent(forKey: .level)
        imageQuality = try container.decodeLossyIntIfPresent(forKey: .imageQuality)
        language = try container.decodeLossyStringIfPresent(forKey: .language)
        dpi = try container.decodeLossyIntIfPresent(forKey: .dpi)
        preprocess = try container.decodeIfPresent(JSONValue.self, forKey: .preprocess)
        note = try container.decodeLossyStringIfPresent(forKey: .note)
        notes = try container.decodeLossyStringIfPresent(forKey: .notes)
        annotation = try container.decodeLossyStringIfPresent(forKey: .annotation)
        requiresReview = try container.decodeLossyBoolIfPresent(forKey: .requiresReview)
        rationale = try container.decodeLossyStringIfPresent(forKey: .rationale)
        calculation = try container.decodeIfPresent(JSONValue.self, forKey: .calculation)
        amount = try container.decodeIfPresent(JSONValue.self, forKey: .amount)
        currency = try container.decodeLossyStringIfPresent(forKey: .currency)
        system = try container.decodeLossyStringIfPresent(forKey: .system)
        items = try container.decodeIfPresent([JSONValue].self, forKey: .items)
        lines = try container.decodeIfPresent([JSONValue].self, forKey: .lines)
        taxMode = try container.decodeLossyStringIfPresent(forKey: .taxMode)
        rounding = try container.decodeLossyStringIfPresent(forKey: .rounding)
        roundingMode = try container.decodeLossyStringIfPresent(forKey: .roundingMode)
        roundOff = try container.decodeIfPresent(JSONValue.self, forKey: .roundOff)
        roundTo = try container.decodeIfPresent(JSONValue.self, forKey: .roundTo)
        expectedTotal = try container.decodeIfPresent(JSONValue.self, forKey: .expectedTotal)
        ocrLanguage = try container.decodeLossyStringIfPresent(forKey: .ocrLanguage)

        let raw = try decoder.container(keyedBy: DynamicCodingKey.self)
        unknownKeys = raw.allKeys
            .filter { key in
                guard !Self.knownKeyNames.contains(key.stringValue) else { return false }
                return (try? raw.decodeNil(forKey: key)) != true
            }
            .map(\.stringValue)
            .sorted()
    }

    var displayTitle: String {
        let definition = OperationCatalog.definition(for: type)
        var heading = definition?.title ?? type
        if let pages {
            heading += " · \(pages.displayLabel)"
        } else if let page {
            heading += " · Page \(page)"
        }
        return heading
    }

    var pageScopeLabel: String {
        if let pages { return pages.displayLabel }
        if let page { return "Page \(page)" }
        return "All pages"
    }

    var editablePageText: String {
        if let pages { return pages.editableText }
        if let page { return String(page) }
        return ""
    }

    var targetSummary: String {
        if let targetText, !targetText.isEmpty {
            if type == "replace_text", let replacementText {
                return "“\(targetText)” → “\(replacementText)”"
            }
            if let replacementText, !replacementText.isEmpty {
                return "“\(targetText)” → “\(replacementText)”"
            }
            return "“\(targetText)”"
        }
        if let text, !text.isEmpty { return "“\(text)”" }
        if let bbox, bbox.count == 4 {
            return String(format: "Box [%.0f, %.0f, %.0f, %.0f]", bbox[0], bbox[1], bbox[2], bbox[3])
        }
        if let header, !header.isEmpty {
            if let footer, !footer.isEmpty { return "Header: \(header) · Footer: \(footer)" }
            return "Header: \(header)"
        }
        if let footer, !footer.isEmpty { return "Footer: \(footer)" }
        if let fields, !fields.isEmpty { return fields.keys.sorted().joined(separator: ", ") }
        if let amount {
            let code = (currency ?? "INR").uppercased()
            if let system, !system.isEmpty {
                return "\(amount.displayString) \(code) (\(system))"
            }
            return "\(amount.displayString) \(code)"
        }

        switch type {
        case "add_searchable_text":
            let lang = (language?.isEmpty == false ? language! : "eng")
            return "Invisible OCR layer (\(lang)) · side-output PDF"
        case "run_ocr":
            let lang = (language?.isEmpty == false ? language! : "eng")
            let targetDPI = dpi ?? 300
            return "\(pageScopeLabel) · \(lang) · \(targetDPI) DPI · JSON side output"
        case "recalculate_totals":
            var parts: [String] = []
            let lineItems = calculation?["items"]?.arrayValue
                ?? calculation?["lines"]?.arrayValue
                ?? items
                ?? lines
            if let count = lineItems?.count, count > 0 {
                parts.append(count == 1 ? "1 line item" : "\(count) line items")
            }
            if let rawMode = (calculation?["tax_mode"]?.stringValue ?? taxMode)?.lowercased(), !rawMode.isEmpty {
                let label: String
                switch rawMode {
                case "cgst_sgst": label = "CGST + SGST"
                case "igst": label = "IGST"
                case "vat": label = "VAT"
                case "none": label = "No tax"
                default: label = rawMode.uppercased()
                }
                parts.append(label)
            }
            if let expected = calculation?["expected_total"] ?? expectedTotal {
                let code = (calculation?["currency"]?.stringValue ?? currency ?? "INR").uppercased()
                parts.append("Expected \(expected.displayString) \(code)")
            } else if let code = (calculation?["currency"]?.stringValue ?? currency)?.uppercased(), !code.isEmpty {
                parts.append(code)
            }
            return parts.isEmpty ? "Deterministic total calculation" : parts.joined(separator: " · ")
        case "generate_corrected_draft":
            var parts: [String] = []
            if let title, !title.isEmpty { parts.append(title) }
            if let subtitle, !subtitle.isEmpty { parts.append(subtitle) }
            let lineItems = calculation?["items"]?.arrayValue ?? calculation?["lines"]?.arrayValue ?? items
            if let count = lineItems?.count, count > 0 {
                parts.append(count == 1 ? "1 item" : "\(count) items")
            }
            parts.append(parts.isEmpty ? "Unsigned revision draft PDF (side output)" : "unsigned draft PDF")
            return parts.joined(separator: " · ")
        case "extract_text":
            return "\(pageScopeLabel) · JSON side output"
        case "extract_tables":
            return "Ruled tables (\(pageScopeLabel)) · JSON side output"
        case "extract_pages":
            return "Save \(pageScopeLabel.lowercased()) as a separate PDF"
        case "split_document":
            if let every { return "Every \(every) page(s) · separate PDFs" }
            if let parts, !parts.isEmpty { return "\(parts.count) part(s) · separate PDFs" }
            return "Split into separate PDFs"
        case "rotate_pages":
            if let angle { return "Rotate \(angle)° clockwise" }
            return "Rotate selected pages"
        case "delete_pages":
            return "Remove \(pageScopeLabel.lowercased()) from output"
        case "reorder_pages":
            if let order, !order.isEmpty {
                let preview = order.prefix(8).map(String.init).joined(separator: ", ")
                return "Order: \(preview)\(order.count > 8 ? "…" : "")"
            }
            return "Reorder document pages"
        case "crop_pages":
            if let box, box.count == 4 {
                return String(format: "Crop box [%.0f, %.0f, %.0f, %.0f]", box[0], box[1], box[2], box[3])
            }
            if let margin { return "Trim \(Int(margin.rounded())) pt margin" }
            return "Trim page margins"
        case "add_page_numbers":
            var parts: [String] = []
            let pos = (position ?? "bottom_center").replacingOccurrences(of: "_", with: " ").capitalized
            parts.append(pos)
            if let format, !format.isEmpty { parts.append(format) }
            if let start { parts.append("start \(start)") }
            return parts.joined(separator: " · ")
        case "update_metadata":
            let present = [("title", title), ("author", author), ("subject", subject),
                           ("keywords", keywords), ("creator", creator), ("producer", producer)]
                .compactMap { key, val -> String? in
                    guard let val, !val.isEmpty else { return nil }
                    return key
                }
            if present == ["title"], let title { return "Title: \(title)" }
            return present.isEmpty ? "Update PDF metadata" : "Fields: \(present.joined(separator: ", "))"
        case "compress":
            let profile = level ?? "lossless"
            if let imageQuality { return "Profile: \(profile) · quality \(imageQuality)%" }
            return "Profile: \(profile)"
        case "merge_documents":
            let count = files?.count ?? 0
            return count == 1 ? "1 PDF file" : "\(count) PDF files"
        case "add_annotation":
            let kind = (annotation ?? "highlight").capitalized
            if let note, !note.isEmpty { return "\(kind): \(note)" }
            return "\(kind) on \(pageScopeLabel.lowercased())"
        default:
            if let level { return "Level: \(level)" }
            if let every { return "Every \(every) page(s)" }
            if let title, !title.isEmpty { return title }
            if let files { return "\(files.count) file(s)" }
            return OperationCatalog.definition(for: type)?.summary
                ?? type.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    /// Returns any encoded non-null snake_case parameter names that are not allowed for this operation type.
    func disallowedEncodedFields(allowed: Set<String>) -> [String] {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        guard let data = try? encoder.encode(self),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        return object
            .compactMap { key, value -> String? in
                guard !(value is NSNull), !allowed.contains(key) else { return nil }
                return key
            }
            .sorted()
    }
}

struct AITurn: Identifiable, Sendable {
    let id = UUID()
    let date: Date
    let instruction: String
    let responseSummary: String
    let rawResponse: String
    let model: String
    let duration: Double
    let usage: ChatUsage?
}

/// Non-destructive visual highlight mapped from a proposed operation onto a PDF page.
struct PDFTargetHighlight: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case destructive
        case edit
        case annotation
    }

    let id: String
    let operationID: String
    let page: Int
    let rect: CGRect
    /// True when `rect` uses upright top-left PDF point coordinates (OCR/PyMuPDF/bbox).
    /// False when `rect` is already in PDFKit raw page coordinate space (bottom-left).
    let isTopLeftSpace: Bool
    let label: String
    let kind: Kind
}

/// Resolves visual preview bounding boxes for proposed plan operations using explicit boxes,
/// cached OCR lines/words, and (when available) PDFKit native text search.
enum PlanHighlightResolver {
    static func resolve(plan: ModificationPlan,
                        enabledIDs: Set<String>,
                        pageCount: Int,
                        ocr: [Int: OCRPageResult],
                        document: PDFDocument? = nil,
                        maxRectsPerOperation: Int = 24) -> [PDFTargetHighlight] {
        var highlights: [PDFTargetHighlight] = []
        for operation in plan.operations where enabledIDs.contains(operation.id) {
            let kind: PDFTargetHighlight.Kind
            switch operation.type {
            case "remove_text", "redact_region": kind = .destructive
            case "add_annotation": kind = .annotation
            default: kind = .edit
            }
            let pages = ModificationPlanValidator.targetPages(operation, pageCount: max(1, pageCount))
            var countForOp = 0

            func append(_ rect: CGRect, page: Int, topLeft: Bool) {
                guard countForOp < maxRectsPerOperation, rect.width > 0.5, rect.height > 0.5 else { return }
                countForOp += 1
                highlights.append(PDFTargetHighlight(
                    id: "\(operation.id)-p\(page)-\(countForOp)",
                    operationID: operation.id,
                    page: page,
                    rect: rect,
                    isTopLeftSpace: topLeft,
                    label: operation.displayTitle,
                    kind: kind
                ))
            }

            if let bbox = operation.bbox, bbox.count == 4 {
                let rect = CGRect(x: bbox[0], y: bbox[1], width: bbox[2] - bbox[0], height: bbox[3] - bbox[1])
                for page in pages { append(rect, page: page, topLeft: true) }
                continue
            }
            if let box = operation.box, box.count == 4 {
                let rect = CGRect(x: box[0], y: box[1], width: box[2] - box[0], height: box[3] - box[1])
                for page in pages { append(rect, page: page, topLeft: true) }
                continue
            }
            guard let rawTarget = operation.targetText?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawTarget.isEmpty else {
                continue
            }
            let mode = operation.match ?? "exact"
            let pageSet = Set(pages)
            var nativeMatchedPages = Set<Int>()

            if let document, mode != "regex" {
                let selections = document.findString(rawTarget, withOptions: [.caseInsensitive])
                for selection in selections {
                    guard countForOp < maxRectsPerOperation else { break }
                    for pdfPage in selection.pages {
                        let pageNumber = document.index(for: pdfPage) + 1
                        guard pageSet.contains(pageNumber) else { continue }
                        let bounds = selection.bounds(for: pdfPage)
                        if bounds.width > 0.5, bounds.height > 0.5 {
                            nativeMatchedPages.insert(pageNumber)
                            append(bounds, page: pageNumber, topLeft: false)
                        }
                    }
                }
            }

            let preferSpan = (operation.type == "replace_text")
            for page in pages where !nativeMatchedPages.contains(page) {
                guard let ocrPage = ocr[page], !ocrPage.lines.isEmpty else { continue }
                for rect in matchRects(target: rawTarget, in: ocrPage, mode: mode, preferSpan: preferSpan) {
                    append(rect, page: page, topLeft: true)
                }
            }
        }
        return highlights
    }

    static func matchRects(target: String,
                           in ocrPage: OCRPageResult,
                           mode: String = "exact",
                           preferSpan: Bool = true) -> [CGRect] {
        let needle = normalizeWhitespace(target).lowercased()
        guard !needle.isEmpty else { return [] }
        let needleTokens = needle.split(separator: " ").map(String.init)
        var rects: [CGRect] = []

        for line in ocrPage.lines {
            let normalizedLine = normalizeWhitespace(line.text).lowercased()
            if mode == "regex" {
                if let regex = try? NSRegularExpression(pattern: target, options: [.caseInsensitive]),
                   regex.firstMatch(in: line.text, range: NSRange(line.text.startIndex..<line.text.endIndex, in: line.text)) != nil {
                    rects.append(line.rect)
                }
                continue
            }
            if normalizedLine == needle {
                rects.append(line.rect)
                continue
            }
            if mode == "exact" || preferSpan {
                let spanRects = wordSpanRects(needleTokens: needleTokens, line: line)
                if !spanRects.isEmpty {
                    rects.append(contentsOf: spanRects)
                    continue
                }
                if let range = line.text.range(of: target, options: [.caseInsensitive]),
                   !line.text.isEmpty,
                   mode == "contains" || isBoundaryMatch(range, in: line.text) {
                    let total = Double(line.text.count)
                    let startOffset = Double(line.text.distance(from: line.text.startIndex, to: range.lowerBound))
                    let length = Double(line.text.distance(from: range.lowerBound, to: range.upperBound))
                    let x = line.rect.minX + line.rect.width * (startOffset / total)
                    let w = max(4.0, line.rect.width * (length / total))
                    rects.append(CGRect(x: x, y: line.rect.minY, width: w, height: line.rect.height))
                    continue
                }
            }
            if mode == "contains", normalizedLine.contains(needle) {
                rects.append(line.rect)
            }
        }
        return rects
    }

    private static func wordSpanRects(needleTokens: [String], line: OCRLine) -> [CGRect] {
        let words = line.words
        guard !needleTokens.isEmpty, words.count >= needleTokens.count else { return [] }
        let wordTokens = words.map { normalizeWhitespace($0.text).lowercased() }
        let span = needleTokens.count
        var rects: [CGRect] = []
        for start in 0...(wordTokens.count - span) {
            if Array(wordTokens[start..<(start + span)]) == needleTokens {
                let union = words[start..<(start + span)].reduce(CGRect.null) { $0.union($1.rect) }
                if !union.isNull { rects.append(union) }
            }
        }
        if !rects.isEmpty { return rects }
        let compactNeedle = needleTokens.joined()
        for start in 0..<words.count {
            var combined = ""
            var union = CGRect.null
            for end in start..<min(words.count, start + 12) {
                combined += wordTokens[end]
                union = union.union(words[end].rect)
                if combined == compactNeedle {
                    if !union.isNull { rects.append(union) }
                    break
                }
                if combined.count >= compactNeedle.count { break }
            }
        }
        return rects
    }

    private static func isBoundaryMatch(_ range: Range<String.Index>, in text: String) -> Bool {
        let leftOK: Bool
        if range.lowerBound == text.startIndex {
            leftOK = true
        } else {
            let prev = text[text.index(before: range.lowerBound)]
            leftOK = !(prev.isLetter || prev.isNumber)
        }
        let rightOK: Bool
        if range.upperBound == text.endIndex {
            rightOK = true
        } else {
            let next = text[range.upperBound]
            rightOK = !(next.isLetter || next.isNumber)
        }
        return leftOK && rightOK
    }

    private static func normalizeWhitespace(_ text: String) -> String {
        text.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

private extension KeyedDecodingContainer {
    private func isMissingOrNull(forKey key: Key) -> Bool {
        !contains(key) || (try? decodeNil(forKey: key)) == true
    }

    private static func strictDouble(from value: JSONValue) -> Double? {
        switch value {
        case .double(let d) where d.isFinite:
            return d
        case .int(let n):
            return Double(n)
        case .string(let s):
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let d = Double(trimmed), d.isFinite else { return nil }
            return d
        default:
            return nil
        }
    }

    private static func strictInt(from value: JSONValue) -> Int? {
        switch value {
        case .int(let n):
            return n
        case .double(let d) where d.isFinite && d.rounded() == d:
            return Int(exactly: d)
        case .string(let s):
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if let n = Int(trimmed) { return n }
            if let d = Double(trimmed), d.isFinite, d.rounded() == d {
                return Int(exactly: d)
            }
            return nil
        default:
            return nil
        }
    }

    func decodeLossyStringIfPresent(forKey key: Key) throws -> String? {
        guard !isMissingOrNull(forKey: key) else { return nil }
        if let value = try? decode(String.self, forKey: key) { return value }
        if (try? decode(Bool.self, forKey: key)) != nil {
            throw DecodingError.typeMismatch(
                String.self,
                .init(codingPath: codingPath + [key], debugDescription: "Expected string or number, found boolean")
            )
        }
        if let value = try? decode(Int.self, forKey: key) { return String(value) }
        if let value = try? decode(Decimal.self, forKey: key), !value.isNaN {
            return NSDecimalNumber(decimal: value).stringValue
        }
        throw DecodingError.typeMismatch(
            String.self,
            .init(codingPath: codingPath + [key], debugDescription: "Expected string or numeric value")
        )
    }

    func decodeLossyStringListIfPresent(forKey key: Key) throws -> [String]? {
        guard !isMissingOrNull(forKey: key) else { return nil }
        if let list = try? decode([String].self, forKey: key) { return list }
        if let single = try? decode(String.self, forKey: key) {
            let trimmed = single.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? [] : [trimmed]
        }
        if let rawList = try? decode([JSONValue].self, forKey: key) {
            return rawList.compactMap { item -> String? in
                switch item {
                case .string(let text):
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    return trimmed.isEmpty ? nil : trimmed
                case .object(let dict):
                    let candidate = dict["message"]?.stringValue
                        ?? dict["text"]?.stringValue
                        ?? dict["warning"]?.stringValue
                    let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    return trimmed.isEmpty ? nil : trimmed
                case .null:
                    return nil
                default:
                    let text = item.displayString.trimmingCharacters(in: .whitespacesAndNewlines)
                    return text.isEmpty ? nil : text
                }
            }
        }
        throw DecodingError.typeMismatch(
            [String].self,
            .init(codingPath: codingPath + [key], debugDescription: "Expected array of warning strings or single string")
        )
    }

    func decodeLossyIntIfPresent(forKey key: Key) throws -> Int? {
        guard !isMissingOrNull(forKey: key) else { return nil }
        if (try? decode(Bool.self, forKey: key)) != nil {
            throw DecodingError.typeMismatch(
                Int.self,
                .init(codingPath: codingPath + [key], debugDescription: "Expected integer, found boolean")
            )
        }
        if let value = try? decode(Int.self, forKey: key) { return value }
        if let value = try? decode(Double.self, forKey: key),
           value.isFinite, value.rounded() == value,
           let exact = Int(exactly: value) {
            return exact
        }
        if let raw = try? decode(String.self, forKey: key) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return nil }
            if let exact = Int(trimmed) { return exact }
            if let d = Double(trimmed), d.isFinite, d.rounded() == d, let exact = Int(exactly: d) {
                return exact
            }
        }
        throw DecodingError.typeMismatch(
            Int.self,
            .init(codingPath: codingPath + [key], debugDescription: "Expected integer value")
        )
    }

    func decodeLossyDoubleIfPresent(forKey key: Key) throws -> Double? {
        guard !isMissingOrNull(forKey: key) else { return nil }
        if (try? decode(Bool.self, forKey: key)) != nil {
            throw DecodingError.typeMismatch(
                Double.self,
                .init(codingPath: codingPath + [key], debugDescription: "Expected number, found boolean")
            )
        }
        if let value = try? decode(Double.self, forKey: key), value.isFinite { return value }
        if let value = try? decode(Int.self, forKey: key) { return Double(value) }
        if let raw = try? decode(String.self, forKey: key) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return nil }
            if let value = Double(trimmed), value.isFinite { return value }
        }
        throw DecodingError.typeMismatch(
            Double.self,
            .init(codingPath: codingPath + [key], debugDescription: "Expected numeric value")
        )
    }

    func decodeLossyBoolIfPresent(forKey key: Key) throws -> Bool? {
        guard !isMissingOrNull(forKey: key) else { return nil }
        if let value = try? decode(Bool.self, forKey: key) { return value }
        if let value = try? decode(Int.self, forKey: key), value == 0 || value == 1 {
            return value == 1
        }
        if let raw = try? decode(String.self, forKey: key) {
            switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "": return nil
            case "true", "yes", "1": return true
            case "false", "no", "0": return false
            default: break
            }
        }
        throw DecodingError.typeMismatch(
            Bool.self,
            .init(codingPath: codingPath + [key], debugDescription: "Expected boolean value")
        )
    }

    func decodeRectIfPresent(forKey key: Key) throws -> [Double]? {
        guard !isMissingOrNull(forKey: key) else { return nil }
        if let list = try? decode([Double].self, forKey: key) { return list }
        if let rawList = try? decode([JSONValue].self, forKey: key) {
            let mapped = rawList.compactMap(Self.strictDouble(from:))
            if mapped.count == rawList.count { return mapped }
        }
        if let dict = try? decode([String: JSONValue].self, forKey: key),
           let x0 = dict["x0"].flatMap(Self.strictDouble(from:)),
           let y0 = dict["y0"].flatMap(Self.strictDouble(from:)),
           let x1 = dict["x1"].flatMap(Self.strictDouble(from:)),
           let y1 = dict["y1"].flatMap(Self.strictDouble(from:)) {
            return [x0, y0, x1, y1]
        }
        throw DecodingError.typeMismatch(
            [Double].self,
            .init(codingPath: codingPath + [key], debugDescription: "Expected [x0, y0, x1, y1] array or object")
        )
    }

    func decodeAlignIfPresent(forKey key: Key) throws -> Double? {
        guard !isMissingOrNull(forKey: key) else { return nil }
        if let numeric = try? decodeLossyDoubleIfPresent(forKey: key) { return numeric }
        if let raw = try? decode(String.self, forKey: key) {
            switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "": return nil
            case "left": return 0
            case "center", "centre": return 1
            case "right": return 2
            case "justify", "justified": return 3
            default: break
            }
        }
        throw DecodingError.typeMismatch(
            Double.self,
            .init(codingPath: codingPath + [key], debugDescription: "Expected numeric alignment or left/center/right/justify")
        )
    }

    func decodeIntArrayIfPresent(forKey key: Key) throws -> [Int]? {
        guard !isMissingOrNull(forKey: key) else { return nil }
        if let list = try? decode([Int].self, forKey: key) { return list }
        if let rawList = try? decode([JSONValue].self, forKey: key) {
            let mapped = rawList.compactMap(Self.strictInt(from:))
            if mapped.count == rawList.count { return mapped }
        }
        throw DecodingError.typeMismatch(
            [Int].self,
            .init(codingPath: codingPath + [key], debugDescription: "Expected array of integers")
        )
    }
}
