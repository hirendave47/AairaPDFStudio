import Foundation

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
    var validationRequired: Bool = true
    var requiresReview: Bool = true

    enum CodingKeys: String, CodingKey {
        case schemaVersion, documentType, summary, operations, warnings, validationRequired, requiresReview
    }

    init(summary: String, operations: [PlanOperation], documentType: String? = nil,
         warnings: [String] = [], validationRequired: Bool = true, requiresReview: Bool = true) {
        self.summary = summary
        self.operations = operations
        self.documentType = documentType
        self.warnings = warnings
        self.validationRequired = validationRequired
        self.requiresReview = requiresReview
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decodeIfPresent(String.self, forKey: .schemaVersion) ?? "1.0"
        documentType = try container.decodeIfPresent(String.self, forKey: .documentType)
        summary = try container.decodeIfPresent(String.self, forKey: .summary) ?? "Proposed changes"
        // Require a valid operations array rather than silently substituting [].
        operations = try container.decode([PlanOperation].self, forKey: .operations)
        warnings = try container.decodeIfPresent([String].self, forKey: .warnings) ?? []
        let decodedValidation = try container.decodeIfPresent(Bool.self, forKey: .validationRequired)
        let decodedReview = try container.decodeIfPresent(Bool.self, forKey: .requiresReview)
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
    var ocrLanguage: String?

    /// Populated when the model emits unsupported fields; rejected by validation.
    var unknownKeys: [String] = []

    enum CodingKeys: String, CodingKey, CaseIterable {
        case id, type, page, pages, targetText, replacementText, match, padding, fill, pixelRedaction,
             text, textColor, align, bbox, position, angle, opacity, rotation, font, fontSize, color,
             header, footer, start, format, skipFirstPage, order, parts, every, margin, box, fields,
             flatten, title, subtitle, author, subject, keywords, files, output, level, imageQuality,
             language, dpi, preprocess, note, notes, annotation, requiresReview, rationale,
             calculation, amount, currency, system, items, ocrLanguage
    }

    private static let knownKeyNames: Set<String> = Set(CodingKeys.allCases.map(\.rawValue))

    init(id: String, type: String) {
        self.id = id
        self.type = type
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        type = try container.decode(String.self, forKey: .type)
        page = try container.decodeIfPresent(Int.self, forKey: .page)
        pages = try container.decodeIfPresent(PageSpec.self, forKey: .pages)
        targetText = try container.decodeIfPresent(String.self, forKey: .targetText)
        replacementText = try container.decodeIfPresent(String.self, forKey: .replacementText)
        match = try container.decodeIfPresent(String.self, forKey: .match)
        padding = try container.decodeIfPresent(Double.self, forKey: .padding)
        fill = try container.decodeIfPresent(String.self, forKey: .fill)
        pixelRedaction = try container.decodeIfPresent(Bool.self, forKey: .pixelRedaction)
        text = try container.decodeIfPresent(String.self, forKey: .text)
        textColor = try container.decodeIfPresent(String.self, forKey: .textColor)
        align = try container.decodeIfPresent(Double.self, forKey: .align)
        bbox = try container.decodeIfPresent([Double].self, forKey: .bbox)
        position = try container.decodeIfPresent(String.self, forKey: .position)
        angle = try container.decodeIfPresent(Int.self, forKey: .angle)
        opacity = try container.decodeIfPresent(Double.self, forKey: .opacity)
        rotation = try container.decodeIfPresent(Double.self, forKey: .rotation)
        font = try container.decodeIfPresent(String.self, forKey: .font)
        fontSize = try container.decodeIfPresent(Double.self, forKey: .fontSize)
        color = try container.decodeIfPresent(String.self, forKey: .color)
        header = try container.decodeIfPresent(String.self, forKey: .header)
        footer = try container.decodeIfPresent(String.self, forKey: .footer)
        start = try container.decodeIfPresent(Int.self, forKey: .start)
        format = try container.decodeIfPresent(String.self, forKey: .format)
        skipFirstPage = try container.decodeIfPresent(Bool.self, forKey: .skipFirstPage)
        order = try container.decodeIfPresent([Int].self, forKey: .order)
        parts = try container.decodeIfPresent([JSONValue].self, forKey: .parts)
        every = try container.decodeIfPresent(Int.self, forKey: .every)
        margin = try container.decodeIfPresent(Double.self, forKey: .margin)
        box = try container.decodeIfPresent([Double].self, forKey: .box)
        if let dict = try? container.decodeIfPresent([String: JSONValue].self, forKey: .fields) {
            fields = dict.mapValues(\.displayString)
        } else {
            fields = try container.decodeIfPresent([String: String].self, forKey: .fields)
        }
        flatten = try container.decodeIfPresent(Bool.self, forKey: .flatten)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        subtitle = try container.decodeIfPresent(String.self, forKey: .subtitle)
        author = try container.decodeIfPresent(String.self, forKey: .author)
        subject = try container.decodeIfPresent(String.self, forKey: .subject)
        keywords = try container.decodeIfPresent(String.self, forKey: .keywords)
        files = try container.decodeIfPresent([String].self, forKey: .files)
        output = try container.decodeIfPresent(String.self, forKey: .output)
        level = try container.decodeIfPresent(String.self, forKey: .level)
        imageQuality = try container.decodeIfPresent(Int.self, forKey: .imageQuality)
        language = try container.decodeIfPresent(String.self, forKey: .language)
        dpi = try container.decodeIfPresent(Int.self, forKey: .dpi)
        preprocess = try container.decodeIfPresent(JSONValue.self, forKey: .preprocess)
        note = try container.decodeIfPresent(String.self, forKey: .note)
        notes = try container.decodeIfPresent(String.self, forKey: .notes)
        annotation = try container.decodeIfPresent(String.self, forKey: .annotation)
        requiresReview = try container.decodeIfPresent(Bool.self, forKey: .requiresReview)
        rationale = try container.decodeIfPresent(String.self, forKey: .rationale)
        calculation = try container.decodeIfPresent(JSONValue.self, forKey: .calculation)
        amount = try container.decodeIfPresent(JSONValue.self, forKey: .amount)
        currency = try container.decodeIfPresent(String.self, forKey: .currency)
        system = try container.decodeIfPresent(String.self, forKey: .system)
        items = try container.decodeIfPresent([JSONValue].self, forKey: .items)
        ocrLanguage = try container.decodeIfPresent(String.self, forKey: .ocrLanguage)

        let raw = try decoder.container(keyedBy: DynamicCodingKey.self)
        unknownKeys = raw.allKeys
            .map(\.stringValue)
            .filter { !Self.knownKeyNames.contains($0) }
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

    var targetSummary: String {
        if let targetText, !targetText.isEmpty {
            if let replacementText, !replacementText.isEmpty {
                return "“\(targetText)” → “\(replacementText)”"
            }
            return "“\(targetText)”"
        }
        if let text, !text.isEmpty { return "“\(text)”" }
        if let bbox, bbox.count == 4 {
            return String(format: "Box [%.0f, %.0f, %.0f, %.0f]", bbox[0], bbox[1], bbox[2], bbox[3])
        }
        if let header { return header }
        if let footer { return footer }
        if let fields { return fields.keys.sorted().joined(separator: ", ") }
        if let amount { return "\(amount.displayString) \(currency ?? "INR")" }
        if let level { return "Level: \(level)" }
        if let every { return "Every \(every) page(s)" }
        if let title { return title }
        if let files { return "\(files.count) file(s)" }
        return type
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
