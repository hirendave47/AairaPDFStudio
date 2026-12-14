import Foundation
import PDFKit
import Vision

/// Apple Vision OCR (primary engine on Apple Silicon) with a Tesseract
/// fallback backed by the Python engine.
actor OCRService {
    enum Engine: String, Sendable {
        case vision, tesseract
    }

    struct OCRFailure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Renders a PDF page to a CGImage at the requested DPI.
    nonisolated static func rasterize(page: PDFPage, dpi: CGFloat) throws -> CGImage {
        let bounds = page.bounds(for: .mediaBox)
        let scale = max(1.0, dpi / 72.0)
        let width = max(1, Int(bounds.width * scale))
        let height = max(1, Int(bounds.height * scale))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil,
                                      width: width,
                                      height: height,
                                      bitsPerComponent: 8,
                                      bytesPerRow: 0,
                                      space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw OCRFailure(message: "Could not create a rendering context for this page.")
        }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: scale, y: scale)
        // PDFPage.draw already applies the page rotation.
        let rotated = page.rotation % 180 != 0
        let drawBounds = rotated
            ? CGRect(x: 0, y: 0, width: bounds.height, height: bounds.width)
            : CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height)
        context.translateBy(x: 0, y: drawBounds.height - bounds.height)
        if rotated {
            context.translateBy(x: 0, y: -bounds.width)
            context.rotate(by: .pi / 2)
        }
        page.draw(with: .mediaBox, to: context)
        guard let image = context.makeImage() else {
            throw OCRFailure(message: "Vision could not rasterise this page.")
        }
        return image
    }

    func recognize(page: PDFPage,
                   pageNumber: Int,
                   languages: [String] = ["en-US"],
                   dpi: CGFloat = 300) async throws -> OCRPageResult {
        let start = Date()
        let image = try Self.rasterize(page: page, dpi: dpi)
        let bounds = page.bounds(for: .mediaBox)
        let rotated = page.rotation % 180 != 0
        let pageWidth = rotated ? bounds.height : bounds.width
        let pageHeight = rotated ? bounds.width : bounds.height

        let observations = try await recognizeText(in: image, languages: languages)
        let lines: [OCRLine] = observations.compactMap { observation in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            let box = observation.boundingBox
            let rect = CGRect(x: box.minX * pageWidth,
                              y: box.minY * pageHeight,
                              width: box.width * pageWidth,
                              height: box.height * pageHeight)
            return OCRLine(text: candidate.string, rect: rect,
                           confidence: Double(candidate.confidence), words: [])
        }
        return OCRPageResult(page: pageNumber, lines: lines,
                             imageSize: CGSize(width: image.width, height: image.height),
                             duration: Date().timeIntervalSince(start), engine: "vision")
    }

    private func recognizeText(in image: CGImage, languages: [String]) async throws -> [VNRecognizedTextObservation] {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.usesLanguageCorrection = true
                request.recognitionLanguages = languages
                if #available(macOS 13.0, *) {
                    request.revision = VNRecognizeTextRequestRevision3
                }
                let handler = VNImageRequestHandler(cgImage: image,
                                                    orientation: .up,
                                                    options: [:])
                do {
                    try handler.perform([request])
                    let observations = (request.results ?? [])
                        .sorted { first, second in
                            if abs(first.boundingBox.midY - second.boundingBox.midY) < 0.01 {
                                return first.boundingBox.minX < second.boundingBox.minX
                            }
                            return first.boundingBox.midY > second.boundingBox.midY
                        }
                    continuation.resume(returning: observations)
                } catch {
                    continuation.resume(throwing: OCRFailure(message: "Vision OCR failed: \(error.localizedDescription)"))
                }
            }
        }
    }

    /// Tesseract fallback via the Python engine (used when Vision confidence is low).
    func recognizeWithTesseract(pdfPath: String,
                                pageNumber: Int,
                                pythonExecutable: String,
                                language: String = "eng") async throws -> OCRPageResult {
        let start = Date()
        let value = try await PythonBridge.shared.call(
            command: "ocr",
            pdf: pdfPath,
            args: ["pages": .array([.int(pageNumber)]), "language": .string(language), "dpi": .int(300)],
            pythonExecutable: pythonExecutable,
            timeout: 240)
        struct Response: Decodable {
            struct Page: Decodable {
                struct Line: Decodable {
                    struct Word: Decodable {
                        let text: String
                        let rect: [Double]
                        let confidence: Double
                    }
                    let text: String
                    let rect: [Double]
                    let words: [Word]
                }
                let page: Int
                let lines: [Line]
            }
            let pages: [Page]
        }
        let decoded: Response = try await PythonBridge.shared.decode(Response.self, from: value)
        guard let page = decoded.pages.first else {
            return OCRPageResult(page: pageNumber, lines: [], imageSize: .zero,
                                 duration: Date().timeIntervalSince(start), engine: "tesseract")
        }
        let lines = page.lines.map { line in
            let rect = CGRect(x: line.rect[0], y: line.rect[1],
                              width: line.rect[2] - line.rect[0],
                              height: line.rect[3] - line.rect[1])
            let words = line.words.map { word in
                OCRWord(text: word.text,
                        rect: CGRect(x: word.rect[0], y: word.rect[1],
                                     width: word.rect[2] - word.rect[0],
                                     height: word.rect[3] - word.rect[1]),
                        confidence: word.confidence)
            }
            let confidence = words.isEmpty ? 0.9
                : words.reduce(0) { $0 + $1.confidence } / Double(words.count)
            return OCRLine(text: line.text, rect: rect, confidence: confidence, words: words)
        }
        return OCRPageResult(page: pageNumber, lines: lines, imageSize: .zero,
                             duration: Date().timeIntervalSince(start), engine: "tesseract")
    }
}
