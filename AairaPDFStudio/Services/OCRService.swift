import CoreImage
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers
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

    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    /// Returns the displayed page dimensions in PDF points after accounting for
    /// 90°/270° page rotation.
    nonisolated static func displayPageSize(for page: PDFPage) -> CGSize {
        let bounds = page.bounds(for: .mediaBox)
        let rotated = abs(page.rotation) % 180 != 0
        return rotated
            ? CGSize(width: bounds.height, height: bounds.width)
            : CGSize(width: bounds.width, height: bounds.height)
    }

    /// Converts a normalized Vision bounding box (bottom-left origin) into
    /// top-left PDF point coordinates matching PyMuPDF and Tesseract output.
    nonisolated static func visionRectToPDFTopLeft(_ box: CGRect, pageSize: CGSize) -> CGRect {
        CGRect(
            x: box.minX * pageSize.width,
            y: (1.0 - box.maxY) * pageSize.height,
            width: box.width * pageSize.width,
            height: box.height * pageSize.height
        )
    }

    /// Renders a PDF page upright to an sRGB CGImage at the requested DPI,
    /// safely capping pixel dimensions against `maxMegapixels`.
    nonisolated static func rasterize(page: PDFPage,
                                      dpi: CGFloat,
                                      maxMegapixels: Int = 100) throws -> CGImage {
        let displaySize = displayPageSize(for: page)
        guard displaySize.width > 0, displaySize.height > 0 else {
            throw OCRFailure(message: "Page has empty dimensions and cannot be rasterised.")
        }
        var scale = max(1.0, dpi / 72.0)
        if maxMegapixels > 0 {
            let limit = Double(maxMegapixels) * 1_000_000.0
            let planned = Double(displaySize.width * scale) * Double(displaySize.height * scale)
            if planned > limit && planned > 0 {
                scale *= CGFloat(sqrt(limit / planned))
            }
        }
        let width = max(1, Int((displaySize.width * scale).rounded()))
        let height = max(1, Int((displaySize.height * scale).rounded()))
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
        context.interpolationQuality = .high
        context.scaleBy(x: scale, y: scale)
        // PDFPage.draw(with:to:) honors the page rotation and maps the box into
        // upright (0, 0, displaySize.width, displaySize.height) space.
        page.draw(with: .mediaBox, to: context)
        guard let image = context.makeImage() else {
            throw OCRFailure(message: "Vision could not rasterise this page.")
        }
        return image
    }

    /// Applies optional CoreImage cleanup (grayscale, contrast boost, denoise)
    /// to a temporary raster without touching the PDF.
    nonisolated static func preprocess(_ image: CGImage, options: OCRPreprocessOptions) -> CGImage {
        guard options.enabled else { return image }
        var ciImage = CIImage(cgImage: image)
        if options.grayscale, let mono = CIFilter(name: "CIPhotoEffectMono") {
            mono.setValue(ciImage, forKey: kCIInputImageKey)
            if let out = mono.outputImage { ciImage = out }
        }
        if options.contrast, let controls = CIFilter(name: "CIColorControls") {
            controls.setValue(ciImage, forKey: kCIInputImageKey)
            controls.setValue(1.25, forKey: kCIInputContrastKey)
            controls.setValue(0.02, forKey: kCIInputBrightnessKey)
            if let out = controls.outputImage { ciImage = out }
        }
        if options.denoise, let noise = CIFilter(name: "CINoiseReduction") {
            noise.setValue(ciImage, forKey: kCIInputImageKey)
            noise.setValue(0.02, forKey: "inputNoiseLevel")
            noise.setValue(0.4, forKey: "inputSharpness")
            if let out = noise.outputImage { ciImage = out }
        }
        return ciContext.createCGImage(ciImage, from: ciImage.extent) ?? image
    }

    /// Renders a PDF page as a compact base64 JPEG data URL for optional local
    /// vision-model inspection on low-confidence scanned pages.
    nonisolated static func renderJPEGDataURL(page: PDFPage,
                                              dpi: CGFloat = 120,
                                              quality: CGFloat = 0.78,
                                              maxMegapixels: Int = 25) -> String? {
        guard let cgImage = try? rasterize(page: page, dpi: dpi, maxMegapixels: maxMegapixels) else {
            return nil
        }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, UTType.jpeg.identifier as CFString, 1, nil
        ) else { return nil }
        let props = [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
        CGImageDestinationAddImage(destination, cgImage, props)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return "data:image/jpeg;base64," + (data as Data).base64EncodedString()
    }

    func recognize(page: PDFPage,
                   pageNumber: Int,
                   languages: [String] = ["en-US"],
                   dpi: CGFloat = 300,
                   preprocessOptions: OCRPreprocessOptions = OCRPreprocessOptions(),
                   maxMegapixels: Int = 100) async throws -> OCRPageResult {
        let start = Date()
        let rawImage = try Self.rasterize(page: page, dpi: dpi, maxMegapixels: maxMegapixels)
        let image = Self.preprocess(rawImage, options: preprocessOptions)
        let pageSize = Self.displayPageSize(for: page)

        let observations = try await recognizeText(in: image, languages: languages)
        let lines: [OCRLine] = observations.compactMap { observation in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            let rect = Self.visionRectToPDFTopLeft(observation.boundingBox, pageSize: pageSize)
            let words = Self.extractWords(from: candidate, pageSize: pageSize)
            return OCRLine(
                text: candidate.string,
                rect: rect,
                confidence: Double(candidate.confidence),
                words: words
            )
        }
        return OCRPageResult(
            page: pageNumber,
            lines: lines,
            imageSize: CGSize(width: image.width, height: image.height),
            duration: Date().timeIntervalSince(start),
            engine: "vision"
        )
    }

    private nonisolated static func extractWords(from candidate: VNRecognizedText,
                                                 pageSize: CGSize) -> [OCRWord] {
        let full = candidate.string
        var words: [OCRWord] = []
        full.enumerateSubstrings(in: full.startIndex..<full.endIndex, options: .byWords) { sub, range, _, _ in
            guard let sub, !sub.isEmpty,
                  let boxObservation = try? candidate.boundingBox(for: range) else { return }
            let rect = visionRectToPDFTopLeft(boxObservation.boundingBox, pageSize: pageSize)
            words.append(OCRWord(text: sub, rect: rect, confidence: Double(candidate.confidence)))
        }
        return words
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

    /// Tesseract OCR via the Python engine.
    func recognizeWithTesseract(pdfPath: String,
                                pageNumber: Int,
                                pythonExecutable: String,
                                language: String = "eng",
                                dpi: Int = 300,
                                preprocessOptions: OCRPreprocessOptions = OCRPreprocessOptions()) async throws -> OCRPageResult {
        let start = Date()
        var args: [String: JSONValue] = [
            "pages": .array([.int(pageNumber)]),
            "language": .string(language),
            "dpi": .int(max(72, dpi))
        ]
        if let prep = preprocessOptions.asJSONValue {
            args["preprocess"] = prep
        }
        let value = try await PythonBridge.shared.call(
            command: "ocr",
            pdf: pdfPath,
            args: args,
            pythonExecutable: pythonExecutable,
            timeout: 240
        )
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
        let decoded: Response = try PythonBridge.shared.decode(Response.self, from: value)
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
