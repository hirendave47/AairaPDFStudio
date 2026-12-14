import CoreGraphics
import Foundation

struct OCRWord: Identifiable, Hashable, Sendable {
    var id: String { "\(text)-\(rect.origin.x)-\(rect.origin.y)" }
    let text: String
    let rect: CGRect
    let confidence: Double
}

struct OCRLine: Identifiable, Hashable, Sendable {
    var id: String { "\(text)-\(rect.origin.x)-\(rect.origin.y)" }
    let text: String
    let rect: CGRect
    let confidence: Double
    let words: [OCRWord]
}

struct OCRPageResult: Identifiable, Hashable, Sendable {
    var id: Int { page }
    let page: Int
    let lines: [OCRLine]
    let imageSize: CGSize
    let duration: Double
    let engine: String

    var text: String { lines.map(\.text).joined(separator: "\n") }

    var averageConfidence: Double {
        let values = lines.flatMap { [$0.confidence] + $0.words.map(\.confidence) }
        guard !values.isEmpty else { return 0 }
        return values.reduce(0, +) / Double(values.count)
    }

    var isLowConfidence: Bool { averageConfidence > 0 && averageConfidence < 0.6 }
}
