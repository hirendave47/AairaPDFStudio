import Foundation

struct ModificationPlan: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var schemaVersion: String = "1.0"
    var documentType: String?
    var summary: String
    var operations: [PlanOperation]
    var warnings: [String] = []
    var requiresReview: Bool = true

    enum CodingKeys: String, CodingKey {
        case schemaVersion, documentType, summary, operations, warnings, requiresReview
    }

    init(summary: String, operations: [PlanOperation], documentType: String? = nil,
         warnings: [String] = [], requiresReview: Bool = true) {
        self.summary = summary
        self.operations = operations
        self.documentType = documentType
        self.warnings = warnings
        self.requiresReview = requiresReview
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = (try? container.decode(String.self, forKey: .schemaVersion)) ?? "1.0"
        documentType = try? container.decodeIfPresent(String.self, forKey: .documentType)
        summary = (try? container.decode(String.self, forKey: .summary)) ?? "Proposed changes"
        operations = (try? container.decode([PlanOperation].self, forKey: .operations)) ?? []
        warnings = (try? container.decode([String].self, forKey: .warnings)) ?? []
        requiresReview = (try? container.decode(Bool.self, forKey: .requiresReview)) ?? true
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
    var text: String?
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
    var margin: Double?
    var box: [Double]?
    var fields: [String: String]?
    var title: String?
    var author: String?
    var subject: String?
    var keywords: String?
    var files: [String]?
    var output: String?
    var note: String?
    var annotation: String?
    var requiresReview: Bool?
    var rationale: String?
    var calculation: JSONValue?
    var ocrLanguage: String?

    enum CodingKeys: String, CodingKey {
        case id, type, page, pages, targetText, replacementText, match, padding, fill, text,
             bbox, position, angle, opacity, rotation, font, fontSize, color, header, footer,
             start, format, skipFirstPage, order, margin, box, fields, title, author, subject,
             keywords, files, output, note, annotation, requiresReview, rationale, calculation,
             ocrLanguage
    }

    init(id: String, type: String) {
        self.id = id
        self.type = type
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? container.decodeIfPresent(String.self, forKey: .id)) ?? UUID().uuidString
        type = (try? container.decode(String.self, forKey: .type)) ?? ""
        page = try? container.decodeIfPresent(Int.self, forKey: .page)
        pages = try? container.decodeIfPresent(PageSpec.self, forKey: .pages)
        targetText = try? container.decodeIfPresent(String.self, forKey: .targetText)
        replacementText = try? container.decodeIfPresent(String.self, forKey: .replacementText)
        match = try? container.decodeIfPresent(String.self, forKey: .match)
        padding = try? container.decodeIfPresent(Double.self, forKey: .padding)
        fill = try? container.decodeIfPresent(String.self, forKey: .fill)
        text = try? container.decodeIfPresent(String.self, forKey: .text)
        bbox = try? container.decodeIfPresent([Double].self, forKey: .bbox)
        position = try? container.decodeIfPresent(String.self, forKey: .position)
        angle = try? container.decodeIfPresent(Int.self, forKey: .angle)
        opacity = try? container.decodeIfPresent(Double.self, forKey: .opacity)
        rotation = try? container.decodeIfPresent(Double.self, forKey: .rotation)
        font = try? container.decodeIfPresent(String.self, forKey: .font)
        fontSize = try? container.decodeIfPresent(Double.self, forKey: .fontSize)
        color = try? container.decodeIfPresent(String.self, forKey: .color)
        header = try? container.decodeIfPresent(String.self, forKey: .header)
        footer = try? container.decodeIfPresent(String.self, forKey: .footer)
        start = try? container.decodeIfPresent(Int.self, forKey: .start)
        format = try? container.decodeIfPresent(String.self, forKey: .format)
        skipFirstPage = try? container.decodeIfPresent(Bool.self, forKey: .skipFirstPage)
        order = try? container.decodeIfPresent([Int].self, forKey: .order)
        margin = try? container.decodeIfPresent(Double.self, forKey: .margin)
        box = try? container.decodeIfPresent([Double].self, forKey: .box)
        fields = try? container.decodeIfPresent([String: String].self, forKey: .fields)
        title = try? container.decodeIfPresent(String.self, forKey: .title)
        author = try? container.decodeIfPresent(String.self, forKey: .author)
        subject = try? container.decodeIfPresent(String.self, forKey: .subject)
        keywords = try? container.decodeIfPresent(String.self, forKey: .keywords)
        files = try? container.decodeIfPresent([String].self, forKey: .files)
        output = try? container.decodeIfPresent(String.self, forKey: .output)
        note = try? container.decodeIfPresent(String.self, forKey: .note)
        annotation = try? container.decodeIfPresent(String.self, forKey: .annotation)
        requiresReview = try? container.decodeIfPresent(Bool.self, forKey: .requiresReview)
        rationale = try? container.decodeIfPresent(String.self, forKey: .rationale)
        calculation = try? container.decodeIfPresent(JSONValue.self, forKey: .calculation)
        ocrLanguage = try? container.decodeIfPresent(String.self, forKey: .ocrLanguage)
    }

    var displayTitle: String {
        let definition = OperationCatalog.definition(for: type)
        var title = definition?.title ?? type
        if let pages {
            title += " · \(pages.displayLabel)"
        } else if let page {
            title += " · Page \(page)"
        }
        return title
    }

    var targetSummary: String {
        if let targetText, !targetText.isEmpty {
            if let replacementText, !replacementText.isEmpty {
                return "“\(targetText)” → “\(replacementText)”"
            }
            return "“\(targetText)”"
        }
        if let text, !text.isEmpty { return "“\(text)”" }
        if let header { return header }
        if let footer { return footer }
        if let fields { return fields.keys.sorted().joined(separator: ", ") }
        return type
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
