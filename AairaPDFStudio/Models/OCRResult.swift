import CoreGraphics
import Foundation

struct OCRWord: Codable, Identifiable, Hashable, Sendable {
    var id: String { "\(text)-\(rect.origin.x)-\(rect.origin.y)" }
    let text: String
    let rect: CGRect
    let confidence: Double
}

struct OCRLine: Codable, Identifiable, Hashable, Sendable {
    var id: String { "\(text)-\(rect.origin.x)-\(rect.origin.y)" }
    let text: String
    let rect: CGRect
    let confidence: Double
    let words: [OCRWord]
}

struct OCRPageResult: Codable, Identifiable, Hashable, Sendable {
    var id: Int { page }
    let page: Int
    let lines: [OCRLine]
    let imageSize: CGSize
    let duration: Double
    let engine: String

    var engineDisplayName: String {
        engine.lowercased() == "tesseract" ? "Tesseract" : "Apple Vision"
    }

    var text: String { lines.map(\.text).joined(separator: "\n") }

    var averageConfidence: Double {
        let values = lines.flatMap { line in
            line.words.isEmpty ? [line.confidence] : line.words.map(\.confidence)
        }
        guard !values.isEmpty else { return 0 }
        return values.reduce(0, +) / Double(values.count)
    }

    var isLowConfidence: Bool { lines.isEmpty || averageConfidence < 0.6 }
}
