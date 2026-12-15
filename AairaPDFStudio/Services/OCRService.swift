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

    /// Crops a single PDF-coordinate rectangle (top-left origin) from an upright rasterized
    /// `CGImage` and encodes it as a compact JPEG data URL for specialized OCR verification.
    nonisolated static func cropJPEGDataURL(image: CGImage,
                                            rect: CGRect,
                                            pageSize: CGSize,
                                            paddingPoints: CGFloat = 4.0,
                                            quality: CGFloat = 0.88) -> String? {
        guard pageSize.width > 0, pageSize.height > 0 else { return nil }
        let scaleX = CGFloat(image.width) / pageSize.width
        let scaleY = CGFloat(image.height) / pageSize.height
        let padded = rect.insetBy(dx: -paddingPoints, dy: -paddingPoints)
        let pixelRect = CGRect(
            x: max(0, padded.minX * scaleX),
            y: max(0, padded.minY * scaleY),
            width: min(CGFloat(image.width), padded.width * scaleX),
            height: min(CGFloat(image.height), padded.height * scaleY)
        ).integral
        guard pixelRect.width >= 4, pixelRect.height >= 4,
              let cropped = image.cropping(to: pixelRect) else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, UTType.jpeg.identifier as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, cropped, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return "data:image/jpeg;base64," + (data as Data).base64EncodedString()
    }

    /// Refines uncertain or punctuation-anomalous numeric lines in an Apple Vision `OCRPageResult`
    /// using a specialized oMLX OCR model (e.g. PaddleOCR-VL-1.8-bf16 or GLM-OCR-bf16),
    /// preserving Apple Vision's exact bounding boxes.
    func refineWithOMLX(result: OCRPageResult,
                        page: PDFPage,
                        dpi: CGFloat = 300,
                        preprocessOptions: OCRPreprocessOptions = OCRPreprocessOptions(),
                        maxMegapixels: Int = 100,
                        model: String,
                        client: OMLXClient) async -> (result: OCRPageResult, refinedCount: Int) {
        guard !result.lines.isEmpty else { return (result, 0) }
        guard let rawImage = try? Self.rasterize(page: page, dpi: dpi, maxMegapixels: maxMegapixels) else {
            return (result, 0)
        }
        let image = Self.preprocess(rawImage, options: preprocessOptions)
        let pageSize = Self.displayPageSize(for: page)
        let start = Date()

        func needsVerification(_ text: String, confidence: Double) -> Bool {
            guard text.rangeOfCharacter(from: .decimalDigits) != nil else { return false }
            if confidence < 0.92 { return true }
            if text.contains("..") || text.contains("!") { return true }
            if text.range(of: #"\d,\d{2}(?:\s|$)"#, options: .regularExpression) != nil { return true }
            return false
        }

        var updatedLines = result.lines
        var refinedCount = 0
        var attempts = 0

        for idx in updatedLines.indices {
            if Task.isCancelled || attempts >= 25 { break }
            let line = updatedLines[idx]
            guard needsVerification(line.text, confidence: line.confidence),
                  let dataURL = Self.cropJPEGDataURL(image: image, rect: line.rect, pageSize: pageSize) else {
                continue
            }
            attempts += 1
            guard let recognized = try? await client.recognizeImageText(dataURL: dataURL, model: model) else {
                continue
            }
            let cleaned = recognized
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            guard !cleaned.isEmpty, cleaned.count <= max(80, line.text.count * 2), cleaned != line.text else {
                continue
            }
            let newTokens = cleaned.split(whereSeparator: \.isWhitespace).map(String.init)
            let newWords: [OCRWord]
            if newTokens.count == line.words.count {
                newWords = zip(newTokens, line.words).map { tok, oldWord in
                    OCRWord(text: tok, rect: oldWord.rect, confidence: 0.98)
                }
            } else if newTokens.count == 1 {
                newWords = [OCRWord(text: cleaned, rect: line.rect, confidence: 0.98)]
            } else {
                newWords = line.words
            }
            updatedLines[idx] = OCRLine(text: cleaned, rect: line.rect, confidence: 0.98, words: newWords)
            refinedCount += 1
        }

        guard refinedCount > 0 else { return (result, 0) }
        let updated = OCRPageResult(
            page: result.page,
            lines: updatedLines,
            imageSize: result.imageSize,
            duration: result.duration + Date().timeIntervalSince(start),
            engine: "\(result.engine)+\(model)"
        )
        return (updated, refinedCount)
    }

    func recognize(page: PDFPage,
                   pageNumber: Int,
                   languages: [String] = ["en-US"],
                   dpi: CGFloat = 300,
                   preprocessOptions: OCRPreprocessOptions = OCRPreprocessOptions(),
                   maxMegapixels: Int = 100) async throws -> OCRPageResult {
        try await InferenceGate.shared.withPermit {
            try await self.recognizeUnlocked(
                page: page,
                pageNumber: pageNumber,
                languages: languages,
                dpi: dpi,
                preprocessOptions: preprocessOptions,
                maxMegapixels: maxMegapixels
            )
        }
    }

    private func recognizeUnlocked(page: PDFPage,
                                   pageNumber: Int,
                                   languages: [String],
                                   dpi: CGFloat,
                                   preprocessOptions: OCRPreprocessOptions,
                                   maxMegapixels: Int) async throws -> OCRPageResult {
        let start = Date()
        let rawImage = try Self.rasterize(page: page, dpi: dpi, maxMegapixels: maxMegapixels)
        let image = Self.preprocess(rawImage, options: preprocessOptions)
        let pageSize = Self.displayPageSize(for: page)

        let observations = try await recognizeText(in: image, languages: languages, languageCorrection: true)
        var lines: [OCRLine] = observations.compactMap { observation in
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
        // Language correction often garbles invoice decimals/commas; cross-check low-confidence
        // or punctuation-anomalous numeric lines with a fast strict (no-autocorrect) pass.
        let needsStrictCheck = lines.contains { line in
            let hasDigits = line.text.rangeOfCharacter(from: .decimalDigits) != nil
            return hasDigits && (line.confidence < 0.85 || line.text.contains("..") || line.text.contains("!"))
        }
        if needsStrictCheck,
           let strictObservations = try? await recognizeText(in: image, languages: languages, languageCorrection: false) {
            for idx in lines.indices {
                let current = lines[idx]
                guard current.text.rangeOfCharacter(from: .decimalDigits) != nil else { continue }
                if let match = strictObservations.first(where: { obs in
                    let r = Self.visionRectToPDFTopLeft(obs.boundingBox, pageSize: pageSize)
                    let inter = current.rect.intersection(r)
                    return !inter.isNull && (inter.width * inter.height) > 0.5 * min(current.rect.width * current.rect.height, r.width * r.height)
                }), let candidate = match.topCandidates(1).first {
                    let strictConf = Double(candidate.confidence)
                    let currentGarbled = current.text.contains("..") || current.text.contains("!")
                    let strictClean = !candidate.string.contains("..") && !candidate.string.contains("!")
                    if (currentGarbled && strictClean) || (strictConf > current.confidence + 0.05) {
                        let rect = Self.visionRectToPDFTopLeft(match.boundingBox, pageSize: pageSize)
                        let words = Self.extractWords(from: candidate, pageSize: pageSize)
                        lines[idx] = OCRLine(text: candidate.string, rect: rect, confidence: strictConf, words: words)
                    }
                }
            }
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
        // Split on whitespace (not .byWords) so formatted numbers like "13,135.59"
        // keep a single intact token and bounding box.
        var tokenStart: String.Index?
        var idx = full.startIndex
        while idx < full.endIndex {
            let isSpace = full[idx].unicodeScalars.allSatisfy { CharacterSet.whitespacesAndNewlines.contains($0) }
            if isSpace {
                if let start = tokenStart {
                    let range = start..<idx
                    if let boxObservation = try? candidate.boundingBox(for: range) {
                        let rect = visionRectToPDFTopLeft(boxObservation.boundingBox, pageSize: pageSize)
                        words.append(OCRWord(text: String(full[range]), rect: rect, confidence: Double(candidate.confidence)))
                    }
                    tokenStart = nil
                }
            } else if tokenStart == nil {
                tokenStart = idx
            }
            idx = full.index(after: idx)
        }
        if let start = tokenStart {
            let range = start..<full.endIndex
            if let boxObservation = try? candidate.boundingBox(for: range) {
                let rect = visionRectToPDFTopLeft(boxObservation.boundingBox, pageSize: pageSize)
                words.append(OCRWord(text: String(full[range]), rect: rect, confidence: Double(candidate.confidence)))
            }
        }
        return words
    }

    private func recognizeText(in image: CGImage,
                               languages: [String],
                               languageCorrection: Bool = true) async throws -> [VNRecognizedTextObservation] {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.usesLanguageCorrection = languageCorrection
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
        try await InferenceGate.shared.withPermit {
            try await self.recognizeWithTesseractUnlocked(
                pdfPath: pdfPath,
                pageNumber: pageNumber,
                pythonExecutable: pythonExecutable,
                language: language,
                dpi: dpi,
                preprocessOptions: preprocessOptions
            )
        }
    }

    private func recognizeWithTesseractUnlocked(pdfPath: String,
                                              pageNumber: Int,
                                              pythonExecutable: String,
                                              language: String,
                                              dpi: Int,
                                              preprocessOptions: OCRPreprocessOptions) async throws -> OCRPageResult {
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
