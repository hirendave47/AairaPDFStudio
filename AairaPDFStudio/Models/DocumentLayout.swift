import CoreGraphics
import Foundation

/// Recognized text element produced by OCR (kept separate from layout containers).
struct RecognizedText: Codable, Identifiable, Hashable, Sendable {
    var id: String { "\(page)-\(rect.origin.x)-\(rect.origin.y)-\(text)" }
    let page: Int
    let text: String
    let rect: CGRect
    let confidence: Double
    let engine: String
}

/// Named reusable typography style shared across document elements.
struct TextStyle: Codable, Identifiable, Hashable, Sendable {
    enum Weight: String, Codable, Sendable, CaseIterable {
        case regular, medium, semibold, bold
    }

    enum Alignment: String, Codable, Sendable {
        case left, center, right, justify
    }

    var id: String { name }
    let name: String
    var fontFamily: String
    var weight: Weight
    var italic: Bool
    var fontSize: Double
    var lineHeight: Double
    var paragraphSpacing: Double
    var alignment: Alignment
    var colorHex: String?

    init(name: String,
         fontFamily: String = "Helvetica Neue",
         weight: Weight = .regular,
         italic: Bool = false,
         fontSize: Double = 10.0,
         lineHeight: Double = 13.5,
         paragraphSpacing: Double = 6.0,
         alignment: Alignment = .left,
         colorHex: String? = nil) {
        self.name = name
        self.fontFamily = fontFamily
        self.weight = weight
        self.italic = italic
        self.fontSize = fontSize
        self.lineHeight = lineHeight
        self.paragraphSpacing = paragraphSpacing
        self.alignment = alignment
        self.colorHex = colorHex
    }

    static let title = TextStyle(name: "title", weight: .bold, fontSize: 18, lineHeight: 22, paragraphSpacing: 6)
    static let heading = TextStyle(name: "heading", weight: .semibold, fontSize: 12, lineHeight: 16, paragraphSpacing: 5)
    static let body = TextStyle(name: "body", weight: .regular, fontSize: 10, lineHeight: 13.5, paragraphSpacing: 6)
    static let tableHeader = TextStyle(name: "table_header", weight: .bold, fontSize: 8.5, lineHeight: 11.5, paragraphSpacing: 2)
    static let tableCell = TextStyle(name: "table_cell", weight: .regular, fontSize: 8.5, lineHeight: 11.5, paragraphSpacing: 2)
    static let tableNumeric = TextStyle(name: "table_numeric", weight: .regular, fontSize: 8.5, lineHeight: 11.5, paragraphSpacing: 2, alignment: .right)
    static let tableTotal = TextStyle(name: "table_total", weight: .bold, fontSize: 9.0, lineHeight: 12.0, paragraphSpacing: 2, alignment: .right)
}

struct LayoutPadding: Codable, Hashable, Sendable {
    let top: Double
    let right: Double
    let bottom: Double
    let left: Double
}

struct LayoutContainer: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let kind: String
    let page: Int
    let bounds: [Double]
    let padding: LayoutPadding?
    let styleName: String?
    let singleLine: Bool?
    let clipSafe: Bool?

    var cgRect: CGRect {
        guard bounds.count == 4 else { return .zero }
        return CGRect(x: bounds[0], y: bounds[1], width: bounds[2] - bounds[0], height: bounds[3] - bounds[1])
    }
}

struct ParagraphBlock: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let page: Int
    let bounds: [Double]
    let text: String
    let styleName: String
    let lineCount: Int
}

struct DocumentSection: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let page: Int
    let bounds: [Double]
    let paragraphIds: [String]?
    let tableIds: [String]?
}

struct TableColumn: Codable, Identifiable, Hashable, Sendable {
    var id: Int { index }
    let index: Int
    let x0: Double
    let x1: Double
    let width: Double
    let alignment: String
    let isNumeric: Bool
    let styleName: String
    let inferredFontSize: Double?
    let inferredWeight: String?
}

struct TableRow: Codable, Identifiable, Hashable, Sendable {
    var id: Int { index }
    let index: Int
    let y0: Double
    let y1: Double
    let height: Double
    let isHeader: Bool
    let isSummary: Bool
}

struct TableCell: Codable, Identifiable, Hashable, Sendable {
    var id: String { "\(row)-\(col)" }
    let row: Int
    let col: Int
    let bounds: [Double]
    let text: String
    let alignment: String
    let styleName: String
    let padding: LayoutPadding?
}

struct DocumentTable: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let page: Int
    let bounds: [Double]
    let columns: [TableColumn]
    let rows: [TableRow]
    let cells: [TableCell]
    let hasBorders: Bool
    let verticalRules: [Double]?
    let horizontalRules: [Double]?
    let source: String?
}

struct ProtectedRegion: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let page: Int
    let kind: String
    let bounds: [Double]
    let reason: String
    let immutable: Bool
}
