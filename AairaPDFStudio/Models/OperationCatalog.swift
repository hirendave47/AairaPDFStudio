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
    let parameters: [OperationParameter]

    var requiredParameters: [String] { parameters.filter(\.required).map(\.name) }
}

enum OperationCatalog {
    static let definitions: [OperationDefinition] = [
        OperationDefinition(
            type: "remove_text", title: "Remove text",
            summary: "Permanently removes a text string (native text or scanned pixels) from pages.",
            category: "Content", mutating: true, requiresTextLayer: false,
            parameters: [
                .init(name: "pages", type: "pageSpec", required: true, description: "Pages to modify"),
                .init(name: "target_text", type: "string", required: true, description: "Exact text to remove"),
                .init(name: "match", type: "string", required: false, description: "exact, contains or regex"),
                .init(name: "padding", type: "number", required: false, description: "Extra points around the match"),
                .init(name: "fill", type: "string", required: false, description: "Fill colour, default white")
            ]),
        OperationDefinition(
            type: "replace_text", title: "Replace text",
            summary: "Replaces a string on text-layer pages, attempting to preserve font size and colour.",
            category: "Content", mutating: true, requiresTextLayer: true,
            parameters: [
                .init(name: "page", type: "pageSpec", required: true, description: "Page or pages"),
                .init(name: "target_text", type: "string", required: true, description: "Existing text"),
                .init(name: "replacement_text", type: "string", required: true, description: "New text"),
                .init(name: "font_size", type: "number", required: false, description: "Point size override")
            ]),
        OperationDefinition(
            type: "add_text", title: "Add text",
            summary: "Inserts new text in a given rectangle.",
            category: "Content", mutating: true, requiresTextLayer: false,
            parameters: [
                .init(name: "pages", type: "pageSpec", required: true, description: "Pages to modify"),
                .init(name: "text", type: "string", required: true, description: "Text to insert"),
                .init(name: "bbox", type: "rect", required: false, description: "x0,y0,x1,y1 in points"),
                .init(name: "font_size", type: "number", required: false, description: "Point size")
            ]),
        OperationDefinition(
            type: "add_page_numbers", title: "Add page numbers",
            summary: "Adds page numbers in a chosen position.",
            category: "Layout", mutating: true, requiresTextLayer: false,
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
            summary: "Adds diagonal translucent text behind nothing — drawn on top, preserving content.",
            category: "Layout", mutating: true, requiresTextLayer: false,
            parameters: [
                .init(name: "pages", type: "pageSpec", required: true, description: "Pages"),
                .init(name: "text", type: "string", required: true, description: "Watermark text"),
                .init(name: "opacity", type: "number", required: false, description: "0–1, default 0.18"),
                .init(name: "rotation", type: "number", required: false, description: "Degrees"),
                .init(name: "font_size", type: "number", required: false, description: "Point size")
            ]),
        OperationDefinition(
            type: "add_header_footer", title: "Add header / footer",
            summary: "Adds a header and/or footer line of text.",
            category: "Layout", mutating: true, requiresTextLayer: false,
            parameters: [
                .init(name: "pages", type: "pageSpec", required: true, description: "Pages"),
                .init(name: "header", type: "string", required: false, description: "Header text"),
                .init(name: "footer", type: "string", required: false, description: "Footer text")
            ]),
        OperationDefinition(
            type: "add_annotation", title: "Add annotation",
            summary: "Highlights, underlines or attaches a note to matching text.",
            category: "Annotation", mutating: true, requiresTextLayer: false,
            parameters: [
                .init(name: "pages", type: "pageSpec", required: true, description: "Pages"),
                .init(name: "annotation", type: "string", required: false, description: "highlight, underline or note"),
                .init(name: "target_text", type: "string", required: false, description: "Text to mark"),
                .init(name: "note", type: "string", required: false, description: "Note body")
            ]),
        OperationDefinition(
            type: "rotate_pages", title: "Rotate pages",
            summary: "Rotates pages by a multiple of 90 degrees.",
            category: "Pages", mutating: true, requiresTextLayer: false,
            parameters: [
                .init(name: "pages", type: "pageSpec", required: true, description: "Pages"),
                .init(name: "angle", type: "int", required: true, description: "90, 180 or 270")
            ]),
        OperationDefinition(
            type: "delete_pages", title: "Delete pages",
            summary: "Deletes selected pages.",
            category: "Pages", mutating: true, requiresTextLayer: false,
            parameters: [
                .init(name: "pages", type: "pageSpec", required: true, description: "Pages to delete")
            ]),
        OperationDefinition(
            type: "reorder_pages", title: "Reorder pages",
            summary: "Reorders every page; the list must contain each page once.",
            category: "Pages", mutating: true, requiresTextLayer: false,
            parameters: [
                .init(name: "order", type: "intArray", required: true, description: "New order")
            ]),
        OperationDefinition(
            type: "extract_pages", title: "Extract pages",
            summary: "Writes the selected pages to a separate PDF.",
            category: "Pages", mutating: false, requiresTextLayer: false,
            parameters: [
                .init(name: "pages", type: "pageSpec", required: true, description: "Pages to extract")
            ]),
        OperationDefinition(
            type: "split_document", title: "Split document",
            summary: "Splits the document into parts.",
            category: "Pages", mutating: false, requiresTextLayer: false,
            parameters: [
                .init(name: "parts", type: "array", required: false, description: "Page groups"),
                .init(name: "every", type: "int", required: false, description: "Pages per part")
            ]),
        OperationDefinition(
            type: "crop_pages", title: "Crop pages",
            summary: "Crops page margins without altering content underneath.",
            category: "Layout", mutating: true, requiresTextLayer: false,
            parameters: [
                .init(name: "pages", type: "pageSpec", required: true, description: "Pages"),
                .init(name: "margin", type: "number", required: false, description: "Points to trim")
            ]),
        OperationDefinition(
            type: "merge_documents", title: "Merge documents",
            summary: "Appends other PDFs to this document.",
            category: "Pages", mutating: false, requiresTextLayer: false,
            parameters: [
                .init(name: "files", type: "stringArray", required: true, description: "PDFs to append")
            ]),
        OperationDefinition(
            type: "update_metadata", title: "Update metadata",
            summary: "Updates document title, author, subject or keywords.",
            category: "Metadata", mutating: true, requiresTextLayer: false,
            parameters: [
                .init(name: "title", type: "string", required: false, description: "Document title"),
                .init(name: "author", type: "string", required: false, description: "Author"),
                .init(name: "subject", type: "string", required: false, description: "Subject"),
                .init(name: "keywords", type: "string", required: false, description: "Keywords")
            ]),
        OperationDefinition(
            type: "fill_form", title: "Fill form fields",
            summary: "Writes values into existing AcroForm fields.",
            category: "Forms", mutating: true, requiresTextLayer: false,
            parameters: [
                .init(name: "fields", type: "object", required: true, description: "Field name → value")
            ]),
        OperationDefinition(
            type: "compress", title: "Compress document",
            summary: "Reduces file size via object cleanup or Ghostscript.",
            category: "Optimise", mutating: false, requiresTextLayer: false,
            parameters: [
                .init(name: "level", type: "string", required: false,
                      description: "lossless, screen, ebook, printer or prepress")
            ]),
        OperationDefinition(
            type: "add_searchable_text", title: "Make searchable",
            summary: "Adds an OCR text layer using OCRmyPDF when installed.",
            category: "OCR", mutating: false, requiresTextLayer: false,
            parameters: [
                .init(name: "language", type: "string", required: false, description: "Tesseract language")
            ]),
        OperationDefinition(
            type: "recalculate_totals", title: "Recalculate totals",
            summary: "Runs deterministic arithmetic for invoice-like tables.",
            category: "Financial", mutating: false, requiresTextLayer: false,
            parameters: [
                .init(name: "calculation", type: "object", required: true,
                      description: "items, tax_mode, rounding")
            ])
    ]

    static func definition(for type: String) -> OperationDefinition? {
        definitions.first { $0.type == type }
    }

    static func title(for type: String) -> String {
        definition(for: type)?.title ?? type
    }

    static var knownTypes: Set<String> { Set(definitions.map(\.type)) }

    /// JSON schema advertised to the model for structured plan generation.
    static func planJSONSchema() -> [String: Any] {
        let operationSchema: [String: Any] = [
            "type": "object",
            "required": ["id", "type"],
            "properties": [
                "id": ["type": "string"],
                "type": ["type": "string", "enum": definitions.map(\.type)],
                "pages": ["type": ["integer", "string", "array"],
                          "description": "Required for most operations: 1-based page numbers, \"1-3,5\" or \"all\"."],
                "page": ["type": "integer", "description": "Single 1-based page number."],
                "target_text": ["type": "string",
                                "description": "remove_text/replace_text: the exact existing text, copied from the document."],
                "replacement_text": ["type": "string",
                                     "description": "replace_text: the new text that replaces the target."],
                "text": ["type": "string",
                         "description": "add_text/add_watermark: new text to insert. Never use for remove_text."],
                "match": ["type": "string", "enum": ["exact", "contains", "regex"]],
                "padding": ["type": "number"],
                "position": ["type": "string"],
                "angle": ["type": "integer"],
                "opacity": ["type": "number"],
                "font_size": ["type": "number"],
                "bbox": ["type": "array", "items": ["type": "number"]],
                "order": ["type": "array", "items": ["type": "integer"]],
                "header": ["type": "string"],
                "footer": ["type": "string"],
                "skip_first_page": ["type": "boolean"],
                "start": ["type": "integer"],
                "format": ["type": "string"],
                "fields": ["type": "object"],
                "note": ["type": "string"],
                "annotation": ["type": "string"],
                "title": ["type": "string"],
                "author": ["type": "string"],
                "subject": ["type": "string"],
                "keywords": ["type": "string"],
                "margin": ["type": "number"],
                "level": ["type": "string"],
                "language": ["type": "string"],
                "calculation": ["type": "object"],
                "requires_review": ["type": "boolean"],
                "rationale": ["type": "string"]
            ]
        ]

        return [
            "type": "object",
            "required": ["schema_version", "summary", "operations"],
            "properties": [
                "schema_version": ["type": "string", "enum": ["1.0"]],
                "document_type": ["type": "string"],
                "summary": ["type": "string"],
                "operations": [
                    "type": "array",
                    "items": operationSchema,
                    "minItems": 1
                ],
                "warnings": ["type": "array", "items": ["type": "string"]],
                "requires_review": ["type": "boolean"]
            ]
        ]
    }

    static func catalogPromptTable() -> String {
        definitions.map { definition in
            let params = definition.parameters.map { parameter in
                "\(parameter.name)\(parameter.required ? "*" : ""):\(parameter.type)"
            }.joined(separator: ", ")
            return "- \(definition.type) [\(definition.category)] — \(definition.summary) Params: \(params)"
        }.joined(separator: "\n")
    }
}
