import Foundation

struct OperationParameter: Sendable {
    let name: String
    let type: String
    let required: Bool
    let description: String
}

struct OperationDefinition: Identifiable, Sendable {
    var id: String { type }
    let type: String
    let title: String
    let summary: String
    let category: String
    let mutating: Bool
    let requiresTextLayer: Bool
    let requiredDependencies: [String]
    let supportedPDFTypes: [String]
    let verificationSummary: String
    let parameters: [OperationParameter]

    var requiredParameters: [String] { parameters.filter(\.required).map(\.name) }
}

enum OperationCatalog {
    static let definitions: [OperationDefinition] = [
        OperationDefinition(
            type: "remove_text", title: "Remove text",
            summary: "Permanently removes a text string (native text or scanned pixels) from pages.",
            category: "Content", mutating: true, requiresTextLayer: false,
            requiredDependencies: ["pymupdf"],
            supportedPDFTypes: ["text", "hybrid", "scanned"],
            verificationSummary: "Checks text absence via native search and OCR.",
            parameters: [
                .init(name: "pages", type: "pageSpec", required: true, description: "Pages to modify"),
                .init(name: "target_text", type: "string", required: true, description: "Exact text to remove"),
                .init(name: "match", type: "string", required: false, description: "exact, contains or regex"),
                .init(name: "padding", type: "number", required: false, description: "Extra points around the match"),
                .init(name: "fill", type: "string", required: false, description: "Fill colour, default white"),
                .init(name: "pixel_redaction", type: "bool", required: false, description: "Also erase image pixels")
            ]),
        OperationDefinition(
            type: "redact_region", title: "Redact region",
            summary: "Permanently redacts an explicit bounding box, erasing underlying text and pixels.",
            category: "Content", mutating: true, requiresTextLayer: false,
            requiredDependencies: ["pymupdf"],
            supportedPDFTypes: ["text", "hybrid", "scanned"],
            verificationSummary: "Confirms redaction renders cleanly without exposing underlying content.",
            parameters: [
                .init(name: "pages", type: "pageSpec", required: true, description: "Pages to redact"),
                .init(name: "bbox", type: "rect", required: true, description: "[x0, y0, x1, y1] in top-left PDF points"),
                .init(name: "fill", type: "string", required: false, description: "Fill colour, default black"),
                .init(name: "pixel_redaction", type: "bool", required: false, description: "Erase image pixels (default true)")
            ]),
        OperationDefinition(
            type: "replace_text", title: "Replace text",
            summary: "Replaces a string on text-layer or scanned pages, matching font/size on text pages or patching scanned pixels with sampled background colour.",
            category: "Content", mutating: true, requiresTextLayer: false,
            requiredDependencies: ["pymupdf"],
            supportedPDFTypes: ["text", "hybrid", "scanned"],
            verificationSummary: "Checks target text removed and replacement text present.",
            parameters: [
                .init(name: "page", type: "pageSpec", required: true, description: "Page or pages"),
                .init(name: "target_text", type: "string", required: true, description: "Existing text verbatim"),
                .init(name: "replacement_text", type: "string", required: true, description: "New text"),
                .init(name: "match", type: "string", required: false, description: "exact, contains or regex"),
                .init(name: "bbox", type: "rect", required: false, description: "Optional [x0,y0,x1,y1] region to target one specific occurrence"),
                .init(name: "align", type: "int", required: false, description: "0=left, 1=center, 2=right, 3=justify"),
                .init(name: "padding", type: "number", required: false, description: "Extra points around the match"),
                .init(name: "font", type: "string", required: false, description: "helv, hebo, tiro, tibo, cour, cobo"),
                .init(name: "font_size", type: "number", required: false, description: "Point size override"),
                .init(name: "text_color", type: "string", required: false, description: "Text colour"),
                .init(name: "fill", type: "string", required: false, description: "Background fill colour")
            ]),
        OperationDefinition(
            type: "add_text", title: "Add text",
            summary: "Inserts new text in a given rectangle.",
            category: "Content", mutating: true, requiresTextLayer: false,
            requiredDependencies: ["pymupdf"],
            supportedPDFTypes: ["text", "hybrid", "scanned", "empty"],
            verificationSummary: "Confirms inserted text is searchable on targeted pages.",
            parameters: [
                .init(name: "pages", type: "pageSpec", required: true, description: "Pages to modify"),
                .init(name: "text", type: "string", required: true, description: "Text to insert"),
                .init(name: "bbox", type: "rect", required: false, description: "x0,y0,x1,y1 in points"),
                .init(name: "font", type: "string", required: false, description: "Base-14 font code"),
                .init(name: "font_size", type: "number", required: false, description: "Point size"),
                .init(name: "color", type: "string", required: false, description: "Text colour")
            ]),
        OperationDefinition(
            type: "add_page_numbers", title: "Add page numbers",
            summary: "Adds page numbers in a chosen position.",
            category: "Layout", mutating: true, requiresTextLayer: false,
            requiredDependencies: ["pymupdf"],
            supportedPDFTypes: ["text", "hybrid", "scanned"],
            verificationSummary: "Confirms page count unchanged and pages render cleanly.",
            parameters: [
                .init(name: "pages", type: "pageSpec", required: true, description: "Pages to number"),
                .init(name: "position", type: "string", required: false,
                      description: "bottom_center, bottom_right, bottom_left, top_center…"),
                .init(name: "start", type: "int", required: false, description: "First number"),
                .init(name: "format", type: "string", required: false, description: "{page} of {total}"),
                .init(name: "skip_first_page", type: "bool", required: false, description: "Skip the cover")
            ]),
        OperationDefinition(
            type: "add_watermark", title: "Add watermark",
            summary: "Overlays diagonal translucent text while preserving underlying content.",
            category: "Layout", mutating: true, requiresTextLayer: false,
            requiredDependencies: ["pymupdf"],
            supportedPDFTypes: ["text", "hybrid", "scanned"],
            verificationSummary: "Confirms watermark text appears on targeted pages.",
            parameters: [
                .init(name: "pages", type: "pageSpec", required: true, description: "Pages"),
                .init(name: "text", type: "string", required: true, description: "Watermark text"),
                .init(name: "opacity", type: "number", required: false, description: "0–1, default 0.18"),
                .init(name: "rotation", type: "number", required: false, description: "Degrees"),
                .init(name: "font_size", type: "number", required: false, description: "Point size"),
                .init(name: "color", type: "string", required: false, description: "Watermark colour")
            ]),
        OperationDefinition(
            type: "add_header_footer", title: "Add header / footer",
            summary: "Adds a header and/or footer line of text.",
            category: "Layout", mutating: true, requiresTextLayer: false,
            requiredDependencies: ["pymupdf"],
            supportedPDFTypes: ["text", "hybrid", "scanned"],
            verificationSummary: "Confirms header/footer text appears on targeted pages.",
            parameters: [
                .init(name: "pages", type: "pageSpec", required: true, description: "Pages"),
                .init(name: "header", type: "string", required: false, description: "Header text"),
                .init(name: "footer", type: "string", required: false, description: "Footer text"),
                .init(name: "font_size", type: "number", required: false, description: "Point size")
            ]),
        OperationDefinition(
            type: "add_annotation", title: "Add annotation",
            summary: "Highlights, underlines or attaches a note to matching text or a bbox.",
            category: "Annotation", mutating: true, requiresTextLayer: false,
            requiredDependencies: ["pymupdf"],
            supportedPDFTypes: ["text", "hybrid", "scanned"],
            verificationSummary: "Confirms annotations are added cleanly.",
            parameters: [
                .init(name: "pages", type: "pageSpec", required: true, description: "Pages"),
                .init(name: "annotation", type: "string", required: false, description: "highlight, underline or note"),
                .init(name: "target_text", type: "string", required: false, description: "Text to mark"),
                .init(name: "bbox", type: "rect", required: false, description: "Explicit target box"),
                .init(name: "note", type: "string", required: false, description: "Note body")
            ]),
        OperationDefinition(
            type: "rotate_pages", title: "Rotate pages",
            summary: "Rotates pages by a multiple of 90 degrees.",
            category: "Pages", mutating: true, requiresTextLayer: false,
            requiredDependencies: ["pymupdf"],
            supportedPDFTypes: ["text", "hybrid", "scanned", "empty"],
            verificationSummary: "Confirms final cumulative rotation on every targeted page.",
            parameters: [
                .init(name: "pages", type: "pageSpec", required: true, description: "Pages"),
                .init(name: "angle", type: "int", required: true, description: "90, 180 or 270")
            ]),
        OperationDefinition(
            type: "delete_pages", title: "Delete pages",
            summary: "Deletes selected pages (cannot delete every page).",
            category: "Pages", mutating: true, requiresTextLayer: false,
            requiredDependencies: ["pymupdf"],
            supportedPDFTypes: ["text", "hybrid", "scanned", "empty"],
            verificationSummary: "Confirms output page count decreases as expected.",
            parameters: [
                .init(name: "pages", type: "pageSpec", required: true, description: "Pages to delete")
            ]),
        OperationDefinition(
            type: "reorder_pages", title: "Reorder pages",
            summary: "Reorders every page; the list must contain each page once.",
            category: "Pages", mutating: true, requiresTextLayer: false,
            requiredDependencies: ["pymupdf"],
            supportedPDFTypes: ["text", "hybrid", "scanned", "empty"],
            verificationSummary: "Confirms page count is preserved and all pages render.",
            parameters: [
                .init(name: "order", type: "intArray", required: true, description: "New 1-based page order")
            ]),
        OperationDefinition(
            type: "extract_pages", title: "Extract pages",
            summary: "Writes the selected pages to a separate PDF inside the job folder.",
            category: "Pages", mutating: false, requiresTextLayer: false,
            requiredDependencies: ["pymupdf"],
            supportedPDFTypes: ["text", "hybrid", "scanned", "empty"],
            verificationSummary: "Produces extracted.pdf side output.",
            parameters: [
                .init(name: "pages", type: "pageSpec", required: true, description: "Pages to extract")
            ]),
        OperationDefinition(
            type: "split_document", title: "Split document",
            summary: "Splits the document into separate PDF parts inside the job folder.",
            category: "Pages", mutating: false, requiresTextLayer: false,
            requiredDependencies: ["pymupdf"],
            supportedPDFTypes: ["text", "hybrid", "scanned", "empty"],
            verificationSummary: "Produces numbered split PDF side outputs.",
            parameters: [
                .init(name: "parts", type: "array", required: false, description: "Explicit page groups"),
                .init(name: "every", type: "int", required: false, description: "Pages per part")
            ]),
        OperationDefinition(
            type: "crop_pages", title: "Crop pages",
            summary: "Crops page margins via CropBox without altering underlying content.",
            category: "Layout", mutating: true, requiresTextLayer: false,
            requiredDependencies: ["pymupdf"],
            supportedPDFTypes: ["text", "hybrid", "scanned"],
            verificationSummary: "Confirms valid positive crop boxes that render cleanly.",
            parameters: [
                .init(name: "pages", type: "pageSpec", required: true, description: "Pages"),
                .init(name: "margin", type: "number", required: false, description: "Points to trim"),
                .init(name: "box", type: "rect", required: false, description: "Explicit CropBox [x0,y0,x1,y1]")
            ]),
        OperationDefinition(
            type: "merge_documents", title: "Merge documents",
            summary: "Appends user-selected PDFs to this document (initiated via the Merge UI control).",
            category: "Pages", mutating: false, requiresTextLayer: false,
            requiredDependencies: ["pymupdf"],
            supportedPDFTypes: ["text", "hybrid", "scanned", "empty"],
            verificationSummary: "Produces merged.pdf side output.",
            parameters: [
                .init(name: "files", type: "stringArray", required: true, description: "PDFs chosen via UI")
            ]),
        OperationDefinition(
            type: "update_metadata", title: "Update metadata",
            summary: "Updates document title, author, subject or keywords.",
            category: "Metadata", mutating: true, requiresTextLayer: false,
            requiredDependencies: ["pymupdf"],
            supportedPDFTypes: ["text", "hybrid", "scanned", "empty"],
            verificationSummary: "Confirms valid PDF structure after metadata update.",
            parameters: [
                .init(name: "title", type: "string", required: false, description: "Document title"),
                .init(name: "author", type: "string", required: false, description: "Author"),
                .init(name: "subject", type: "string", required: false, description: "Subject"),
                .init(name: "keywords", type: "string", required: false, description: "Keywords")
            ]),
        OperationDefinition(
            type: "fill_form", title: "Fill form fields",
            summary: "Writes values into existing AcroForm fields (remains editable unless flatten is true).",
            category: "Forms", mutating: true, requiresTextLayer: false,
            requiredDependencies: ["pymupdf"],
            supportedPDFTypes: ["text", "hybrid"],
            verificationSummary: "Confirms targeted fields were populated.",
            parameters: [
                .init(name: "fields", type: "object", required: true, description: "Field name → value"),
                .init(name: "flatten", type: "bool", required: false, description: "Bake fields permanently (default false)")
            ]),
        OperationDefinition(
            type: "compress", title: "Compress document",
            summary: "Reduces file size losslessly, with balanced JPEG re-encoding, or via Ghostscript profiles.",
            category: "Optimise", mutating: false, requiresTextLayer: false,
            requiredDependencies: ["pymupdf"],
            supportedPDFTypes: ["text", "hybrid", "scanned"],
            verificationSummary: "Confirms compressed PDF opens and passes QPDF check.",
            parameters: [
                .init(name: "level", type: "string", required: false,
                      description: "lossless, balanced, screen, ebook, printer or prepress"),
                .init(name: "image_quality", type: "int", required: false, description: "JPEG quality for balanced mode")
            ]),
        OperationDefinition(
            type: "add_searchable_text", title: "Make searchable",
            summary: "Adds an invisible OCR text layer using OCRmyPDF when installed.",
            category: "OCR", mutating: false, requiresTextLayer: false,
            requiredDependencies: ["ocrmypdf"],
            supportedPDFTypes: ["scanned", "hybrid"],
            verificationSummary: "Produces searchable.pdf side output.",
            parameters: [
                .init(name: "language", type: "string", required: false, description: "Tesseract 3-letter language code")
            ]),
        OperationDefinition(
            type: "recalculate_totals", title: "Recalculate totals",
            summary: "Runs deterministic Decimal arithmetic with CGST/SGST, IGST or VAT into a reconciliation JSON side output.",
            category: "Financial", mutating: false, requiresTextLayer: false,
            requiredDependencies: ["python"],
            supportedPDFTypes: ["text", "hybrid", "scanned"],
            verificationSummary: "Verifies subtotal + tax + round_off reconciles with grand_total.",
            parameters: [
                .init(name: "calculation", type: "object", required: true,
                      description: "{currency, tax_mode (cgst_sgst|igst|vat|none), rounding (line|total), rounding_mode (half_up|half_even|down), round_off (bool), round_to (number), items: [{description, quantity, unit_price, tax_rate, discount_amount?, discount_percent?, page?}]}")
            ]),
        OperationDefinition(
            type: "convert_amount_to_words", title: "Amount in words",
            summary: "Formats a monetary value and converts it into words deterministically.",
            category: "Financial", mutating: false, requiresTextLayer: false,
            requiredDependencies: ["python"],
            supportedPDFTypes: ["text", "hybrid", "scanned"],
            verificationSummary: "Returns exact deterministic Indian or international wording.",
            parameters: [
                .init(name: "amount", type: "number", required: true, description: "Amount to convert"),
                .init(name: "currency", type: "string", required: false, description: "INR, USD, EUR, GBP, AED"),
                .init(name: "system", type: "string", required: false, description: "indian or international")
            ]),
        OperationDefinition(
            type: "extract_text", title: "Extract text",
            summary: "Extracts page text into a JSON side output inside the job folder.",
            category: "Extract", mutating: false, requiresTextLayer: false,
            requiredDependencies: ["pymupdf"],
            supportedPDFTypes: ["text", "hybrid"],
            verificationSummary: "Writes extracted-text.json side output.",
            parameters: [
                .init(name: "pages", type: "pageSpec", required: false, description: "Pages to extract")
            ]),
        OperationDefinition(
            type: "extract_tables", title: "Extract tables",
            summary: "Extracts ruled tables via pdfplumber into a JSON side output.",
            category: "Extract", mutating: false, requiresTextLayer: false,
            requiredDependencies: ["pdfplumber"],
            supportedPDFTypes: ["text", "hybrid"],
            verificationSummary: "Writes extracted-tables.json side output.",
            parameters: [
                .init(name: "pages", type: "pageSpec", required: false, description: "Pages to inspect")
            ]),
        OperationDefinition(
            type: "run_ocr", title: "Run OCR export",
            summary: "Runs Tesseract OCR with word confidences into a JSON side output.",
            category: "OCR", mutating: false, requiresTextLayer: false,
            requiredDependencies: ["tesseract"],
            supportedPDFTypes: ["scanned", "hybrid"],
            verificationSummary: "Writes ocr-output.json side output.",
            parameters: [
                .init(name: "pages", type: "pageSpec", required: false, description: "Pages to OCR"),
                .init(name: "dpi", type: "int", required: false, description: "Render DPI (default 300)"),
                .init(name: "language", type: "string", required: false, description: "Tesseract language code")
            ]),
        OperationDefinition(
            type: "generate_corrected_draft", title: "Generate corrected draft",
            summary: "Creates a separate unsigned revision draft PDF (use ONLY when the user explicitly requests a new draft/summary PDF rather than editing pages in place).",
            category: "Financial", mutating: false, requiresTextLayer: false,
            requiredDependencies: ["reportlab"],
            supportedPDFTypes: ["text", "hybrid", "scanned"],
            verificationSummary: "Produces corrected-revision-draft.pdf for fresh authorisation.",
            parameters: [
                .init(name: "title", type: "string", required: false, description: "Draft title"),
                .init(name: "subtitle", type: "string", required: false, description: "Revision subtitle"),
                .init(name: "notes", type: "string", required: false, description: "Explanation of corrections"),
                .init(name: "calculation", type: "object", required: false, description: "Deterministic line-item payload")
            ])
    ]

    static func definition(for type: String) -> OperationDefinition? {
        definitions.first { $0.type == type }
    }

    static func title(for type: String) -> String {
        definition(for: type)?.title ?? type
    }

    static var knownTypes: Set<String> { Set(definitions.map(\.type)) }

    /// Filters the catalog advertised to the LLM so inapplicable operations (empty AcroForms,
    /// text-only extractors on pure scans, or separate draft generation when not requested)
    /// do not bloat context or distract selection.
    static func relevantDefinitions(for document: PDFDocumentInfo?, instruction: String = "") -> [OperationDefinition] {
        let base = definitions.filter { $0.type != "merge_documents" }
        guard let document else { return base }
        let lowered = instruction.lowercased()
        let asks = { (pattern: String) -> Bool in
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                return false
            }
            let range = NSRange(lowered.startIndex..<lowered.endIndex, in: lowered)
            return regex.firstMatch(in: lowered, range: range) != nil
        }

        let isAllText = document.pages.allSatisfy(\.hasText) && !document.pages.isEmpty
        let asksDraft = asks(#"\b(draft|revision\s+(pdf|draft|sheet|copy)|unsigned|summary\s+pdf|corrected\s+copy|separate\s+report)\b"#)
        let asksExtract = asks(#"\b(extract|export\s+(text|table|json|csv)|tables?)\b"#)
        let asksOCR = asks(#"\b(ocr|searchable)\b"#)
        let asksForm = asks(#"\bform\b"#)

        return base.filter { def in
            switch def.type {
            case "fill_form":
                return !document.formFields.isEmpty || asksForm
            case "extract_text", "extract_tables":
                return document.hasTextLayer || asksExtract
            case "run_ocr", "add_searchable_text":
                return !isAllText || asksOCR
            case "generate_corrected_draft":
                return asksDraft
            default:
                return true
            }
        }
    }

    /// Exact per-operation allowed snake_case keys mirroring `Resources/Python/schemas.py`.
    static let allowedFieldsByType: [String: Set<String>] = [
        "remove_text": ["id", "type", "page", "pages", "target_text", "match", "padding", "fill",
                        "pixel_redaction", "ocr_language", "requires_review", "rationale"],
        "replace_text": ["id", "type", "page", "pages", "target_text", "replacement_text", "match",
                         "bbox", "padding", "fill", "text_color", "font", "font_size", "align",
                         "requires_review", "rationale"],
        "add_text": ["id", "type", "page", "pages", "text", "replacement_text", "bbox", "font",
                     "font_size", "color", "align", "requires_review", "rationale"],
        "add_page_numbers": ["id", "type", "page", "pages", "position", "start", "font_size",
                             "margin", "format", "color", "skip_first_page",
                             "requires_review", "rationale"],
        "add_watermark": ["id", "type", "page", "pages", "text", "font_size", "opacity",
                          "rotation", "color", "requires_review", "rationale"],
        "add_header_footer": ["id", "type", "page", "pages", "header", "footer", "font_size",
                              "color", "margin", "requires_review", "rationale"],
        "add_annotation": ["id", "type", "page", "pages", "annotation", "target_text", "match",
                           "bbox", "note", "text", "author", "requires_review", "rationale"],
        "redact_region": ["id", "type", "page", "pages", "bbox", "fill", "pixel_redaction",
                          "requires_review", "rationale"],
        "rotate_pages": ["id", "type", "page", "pages", "angle", "requires_review", "rationale"],
        "delete_pages": ["id", "type", "page", "pages", "requires_review", "rationale"],
        "reorder_pages": ["id", "type", "order", "requires_review", "rationale"],
        "extract_pages": ["id", "type", "page", "pages", "output", "requires_review", "rationale"],
        "split_document": ["id", "type", "parts", "every", "requires_review", "rationale"],
        "crop_pages": ["id", "type", "page", "pages", "margin", "box", "requires_review", "rationale"],
        "merge_documents": ["id", "type", "files", "output", "requires_review", "rationale"],
        "update_metadata": ["id", "type", "title", "author", "subject", "keywords", "creator",
                            "producer", "requires_review", "rationale"],
        "fill_form": ["id", "type", "fields", "flatten", "requires_review", "rationale"],
        "compress": ["id", "type", "level", "image_quality", "output", "requires_review", "rationale"],
        "add_searchable_text": ["id", "type", "language", "output", "requires_review", "rationale"],
        "recalculate_totals": ["id", "type", "calculation", "items", "lines", "tax_mode",
                               "rounding", "rounding_mode", "round_off", "round_to", "currency",
                               "expected_total", "requires_review", "rationale"],
        "convert_amount_to_words": ["id", "type", "amount", "currency", "system",
                                    "requires_review", "rationale"],
        "extract_text": ["id", "type", "page", "pages", "requires_review", "rationale"],
        "extract_tables": ["id", "type", "page", "pages", "requires_review", "rationale"],
        "run_ocr": ["id", "type", "page", "pages", "dpi", "language", "preprocess",
                    "requires_review", "rationale"],
        "generate_corrected_draft": ["id", "type", "title", "subtitle", "notes", "calculation",
                                     "items", "currency", "output", "requires_review", "rationale"]
    ]

    static func allowedFields(for type: String) -> Set<String>? {
        allowedFieldsByType[type]
    }

    private static var calculationObjectSchema: [String: Any] {
        let itemSchema: [String: Any] = [
            "type": "object",
            "required": ["unit_price"],
            "properties": [
                "description": ["type": "string", "description": "Line item name or label."],
                "quantity": ["type": "number", "description": "Quantity (default 1)."],
                "unit_price": ["type": "number", "description": "Unit price / rate before tax (numeric, no commas)."],
                "tax_rate": ["type": "number", "description": "Combined tax percentage, e.g. 18 for 9% CGST + 9% SGST."],
                "discount_percent": ["type": "number"],
                "discount_amount": ["type": "number"],
                "page": ["type": "integer"]
            ]
        ]
        return [
            "type": "object",
            "required": ["items"],
            "description": "Deterministic line-item calculation payload.",
            "properties": [
                "items": ["type": "array", "items": itemSchema],
                "tax_mode": ["type": "string", "enum": ["cgst_sgst", "igst", "vat", "none"]],
                "rounding": ["type": "string", "enum": ["line", "total"]],
                "rounding_mode": ["type": "string", "enum": ["half_up", "half_even", "down"]],
                "round_off": ["type": "boolean", "description": "Round grand total to nearest round_to unit."],
                "round_to": ["type": "number", "description": "Rounding increment when round_off is true (default 1)."],
                "currency": ["type": "string", "description": "ISO currency code, e.g. INR, USD, EUR, GBP, AED."],
                "system": ["type": "string", "enum": ["indian", "international"]],
                "expected_total": ["anyOf": [["type": "number"], ["type": "string"]]]
            ]
        ]
    }

    /// OpenAI-compatible function tool definitions exposed to the local planning agent.
    static func agentToolSchemas(includeVision: Bool, includeCalculation: Bool) -> [[String: Any]] {
        var tools: [[String: Any]] = [
            [
                "type": "function",
                "function": [
                    "name": "read_page",
                    "description": "Read the full, untruncated text and row-grouped OCR of a single 1-based PDF page. Set include_coords=true to print [x0,y0,x1,y1] top-left PDF-point boxes beside each cell.",
                    "parameters": [
                        "type": "object",
                        "required": ["page"],
                        "properties": [
                            "page": ["type": "integer", "description": "1-based page number."],
                            "include_coords": ["type": "boolean", "description": "Include [x0,y0,x1,y1] coordinates per OCR cell."]
                        ]
                    ]
                ]
            ],
            [
                "type": "function",
                "function": [
                    "name": "search_document",
                    "description": "Find every exact, substring, or regex occurrence of text across one page or the entire document, returning surrounding row text and [x0,y0,x1,y1] top-left PDF-point boxes so duplicate occurrences (such as Rate vs Amount or identical prices on separate rows) can be targeted accurately with bbox.",
                    "parameters": [
                        "type": "object",
                        "required": ["query"],
                        "properties": [
                            "query": ["type": "string", "description": "Text or regex pattern to locate."],
                            "page": [
                                "anyOf": [
                                    ["type": "integer"],
                                    ["type": "string"]
                                ],
                                "description": "1-based page number, range string like \"1-2\", or \"all\" (default \"all\")."
                            ],
                            "match": ["type": "string", "enum": ["exact", "contains", "regex"], "description": "Matching mode (default \"exact\")."]
                        ]
                    ]
                ]
            ]
        ]

        if includeVision {
            tools.append([
                "type": "function",
                "function": [
                    "name": "inspect_page_image",
                    "description": "Render and inspect the visual image of a specific PDF page to verify table columns, alignment, handwriting, or layout.",
                    "parameters": [
                        "type": "object",
                        "required": ["page"],
                        "properties": [
                            "page": ["type": "integer", "description": "1-based page number to view."]
                        ]
                    ]
                ]
            ])
        }

        if includeCalculation {
            tools.append([
                "type": "function",
                "function": [
                    "name": "calculate_totals",
                    "description": "Run deterministic 28-digit Decimal arithmetic in Python for line items, CGST/SGST or IGST/VAT, discounts, round-off, grand total, formatted Indian/international strings, and amount-in-words. Always call this before emitting replacement_text for any calculated figure.",
                    "parameters": calculationObjectSchema
                ]
            ])
            tools.append([
                "type": "function",
                "function": [
                    "name": "format_amount",
                    "description": "Deterministically format a monetary value (Indian or international grouping) and convert it into words in Python (useful for tax-amount-in-words or standalone totals).",
                    "parameters": [
                        "type": "object",
                        "required": ["amount"],
                        "properties": [
                            "amount": ["anyOf": [["type": "number"], ["type": "string"]], "description": "Monetary value."],
                            "currency": ["type": "string", "description": "Currency code (default INR)."],
                            "system": ["type": "string", "enum": ["indian", "international"], "description": "Numbering/grouping system."]
                        ]
                    ]
                ]
            ])
        }

        // Keep submit_plan parameters lightweight (flat object array) instead of a 24-branch anyOf union
        // so local open-weight models emit clean function calls; AIPlanner validates immediately and
        // feeds back exact field-level diagnostics on the tool channel if anything needs fixing.
        tools.append([
            "type": "function",
            "function": [
                "name": "submit_plan",
                "description": "Validate and finalize the proposed PDF modification plan. Returns any validation errors so you can fix and re-submit.",
                "parameters": [
                    "type": "object",
                    "required": ["summary", "operations"],
                    "properties": [
                        "document_type": ["type": "string", "description": "invoice, report, letter, form, or other."],
                        "summary": ["type": "string", "description": "Concise one-sentence description of the plan."],
                        "operations": [
                            "type": "array",
                            "minItems": 1,
                            "description": "Ordered list of registered operation objects, each with id, type, and that operation's allowed parameters.",
                            "items": [
                                "type": "object",
                                "required": ["id", "type"],
                                "properties": [
                                    "id": ["type": "string"],
                                    "type": ["type": "string"]
                                ],
                                "additionalProperties": true
                            ]
                        ],
                        "warnings": ["type": "array", "items": ["type": "string"], "description": "At most 3–4 short one-sentence genuine risks or ambiguities."],
                        "limitations": ["type": "array", "items": ["type": "string"], "description": "Brief visual-fidelity or scope constraints."],
                        "notes": ["type": "array", "items": ["type": "string"], "description": "Brief optional informational context."],
                        "requires_review": ["type": "boolean"]
                    ]
                ]
            ]
        ])
        return tools
    }

    /// Per-operation discriminated JSON schema used as a structured-output fallback for oMLX.
    /// Calling with `document == nil` returns all non-merge branches mirroring the full registry.
    static func planJSONSchema(for document: PDFDocumentInfo? = nil, instruction: String = "") -> [String: Any] {
        let pageSpecSchema: [String: Any] = [
            "anyOf": [
                ["type": "integer"],
                ["type": "string"],
                ["type": "array", "items": ["type": "integer"]]
            ],
            "description": "1-based page number, range string like \"1-3,5\", array of integers, or \"all\"."
        ]
        let numberOrStringSchema: [String: Any] = [
            "anyOf": [
                ["type": "number"],
                ["type": "string"]
            ]
        ]

        let propertySchemas: [String: [String: Any]] = [
            "id": ["type": "string", "description": "Unique step id such as operation-001."],
            "pages": pageSpecSchema,
            "page": pageSpecSchema,
            "target_text": ["type": "string",
                            "description": "Exact existing text copied verbatim from the document or user instruction."],
            "replacement_text": ["type": "string", "description": "New text replacing target_text."],
            "text": ["type": "string", "description": "New text to insert or overlay."],
            "match": ["type": "string", "enum": ["exact", "contains", "regex"]],
            "padding": ["type": "number", "description": "Extra points around the matched region."],
            "fill": ["type": "string", "description": "Background fill colour name or #RRGGBB."],
            "color": ["type": "string", "description": "Foreground colour name or #RRGGBB."],
            "text_color": ["type": "string", "description": "Replacement text colour name or #RRGGBB."],
            "align": ["type": "integer", "enum": [0, 1, 2, 3],
                      "description": "Alignment: 0=left, 1=center, 2=right, 3=justify."],
            "pixel_redaction": ["type": "boolean", "description": "Erase underlying image pixels."],
            "position": ["type": "string",
                         "description": "bottom_center, bottom_right, bottom_left, top_center, top_right, or top_left."],
            "angle": ["type": "integer", "enum": [90, 180, 270]],
            "opacity": ["type": "number", "description": "Opacity between 0 and 1."],
            "rotation": ["type": "number", "description": "Rotation angle in degrees."],
            "font": ["type": "string", "description": "Base-14 font code (helv, hebo, tiro, tibo, cour, cobo)."],
            "font_size": ["type": "number", "description": "Font size in PDF points."],
            "bbox": ["type": "array", "items": ["type": "number"],
                     "description": "[x0, y0, x1, y1] in top-left PDF points."],
            "box": ["type": "array", "items": ["type": "number"],
                    "description": "Explicit CropBox [x0, y0, x1, y1] in PDF points."],
            "order": ["type": "array", "items": ["type": "integer"],
                      "description": "Permutation of all 1-based page numbers."],
            "parts": ["type": "array", "items": pageSpecSchema,
                      "description": "Explicit page groups for splitting."],
            "every": ["type": "integer", "description": "Pages per split part."],
            "header": ["type": "string", "description": "Header text."],
            "footer": ["type": "string", "description": "Footer text."],
            "skip_first_page": ["type": "boolean"],
            "start": ["type": "integer", "description": "Starting page number."],
            "format": ["type": "string", "description": "Page number template such as \"{page} of {total}\"."],
            "fields": ["type": "object", "description": "AcroForm field name to value map."],
            "flatten": ["type": "boolean"],
            "note": ["type": "string", "description": "Annotation note body."],
            "notes": ["type": "string", "description": "Revision explanation for corrected draft."],
            "annotation": ["type": "string", "enum": ["highlight", "underline", "note"]],
            "title": ["type": "string"],
            "subtitle": ["type": "string"],
            "author": ["type": "string"],
            "subject": ["type": "string"],
            "keywords": ["type": "string"],
            "creator": ["type": "string"],
            "producer": ["type": "string"],
            "margin": ["type": "number", "description": "Margin in PDF points."],
            "level": ["type": "string", "enum": ["lossless", "balanced", "screen", "ebook", "printer", "prepress"]],
            "image_quality": ["type": "integer", "description": "JPEG quality from 10 to 100."],
            "language": ["type": "string", "description": "Tesseract 3-letter language code."],
            "ocr_language": ["type": "string", "description": "Tesseract 3-letter OCR language override."],
            "dpi": ["type": "integer", "description": "OCR raster DPI."],
            "preprocess": ["type": "object", "description": "Optional scan cleanup flags."],
            "calculation": calculationObjectSchema,
            "items": ["type": "array", "items": ["type": "object"],
                      "description": "Line items for deterministic calculation."],
            "lines": ["type": "array", "items": ["type": "object"],
                      "description": "Alternate line-item list for deterministic calculation."],
            "tax_mode": ["type": "string", "enum": ["cgst_sgst", "igst", "vat", "none"]],
            "rounding": ["type": "string", "enum": ["line", "total"]],
            "rounding_mode": ["type": "string"],
            "round_off": numberOrStringSchema,
            "round_to": numberOrStringSchema,
            "expected_total": numberOrStringSchema,
            "amount": numberOrStringSchema,
            "currency": ["type": "string"],
            "system": ["type": "string", "enum": ["indian", "international"]],
            "requires_review": ["type": "boolean"],
            "rationale": ["type": "string", "description": "Optional brief explanation for this step."]
        ]

        let selected = relevantDefinitions(for: document, instruction: instruction)
        let operationBranches: [[String: Any]] = selected.map { definition in
            let allowed = (allowedFieldsByType[definition.type] ?? ["id", "type"])
                .subtracting(["output", "files"])
            var properties: [String: Any] = [
                "type": ["type": "string", "enum": [definition.type]]
            ]
            for key in allowed where key != "type" {
                if let schema = propertySchemas[key] {
                    properties[key] = schema
                }
            }
            let required = ["id", "type"] + definition.requiredParameters.filter {
                $0 != "id" && $0 != "type" && properties[$0] != nil
            }
            return [
                "type": "object",
                "additionalProperties": false,
                "required": required,
                "properties": properties
            ]
        }

        return [
            "type": "object",
            "additionalProperties": false,
            "required": ["schema_version", "summary", "operations"],
            "properties": [
                "schema_version": ["type": "string", "enum": ["1.0"]],
                "document_type": ["type": "string"],
                "summary": ["type": "string"],
                "operations": [
                    "type": "array",
                    "items": ["anyOf": operationBranches],
                    "minItems": 1
                ],
                "warnings": ["type": "array", "items": ["type": "string"]],
                "limitations": ["type": "array", "items": ["type": "string"]],
                "notes": ["type": "array", "items": ["type": "string"]],
                "validation_required": ["type": "boolean"],
                "requires_review": ["type": "boolean"]
            ]
        ]
    }

    static func catalogPromptTable(for document: PDFDocumentInfo? = nil, instruction: String = "") -> String {
        relevantDefinitions(for: document, instruction: instruction)
            .map { definition in
                let params = definition.parameters.map { parameter in
                    "\(parameter.name)\(parameter.required ? "*" : ""):\(parameter.type)"
                }.joined(separator: ", ")
                return "- \(definition.type) [\(definition.category)] — \(definition.summary) Params: \(params)"
            }
            .joined(separator: "\n")
    }
}
