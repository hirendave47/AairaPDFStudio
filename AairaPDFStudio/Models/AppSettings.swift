import Foundation
import SwiftUI

enum LogLevel: String, Codable, Sendable {
    case info = "INFO"
    case success = "SUCCESS"
    case warning = "WARN"
    case error = "ERROR"
    case debug = "DEBUG"

    var color: Color {
        switch self {
        case .info: return .secondary
        case .success: return .green
        case .warning: return .orange
        case .error: return .red
        case .debug: return .secondary.opacity(0.7)
        }
    }

    var symbol: String {
        switch self {
        case .info: return "info.circle"
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.octagon.fill"
        case .debug: return "ant"
        }
    }
}

private final class CachedTimeFormatter: @unchecked Sendable {
    static let shared = CachedTimeFormatter()
    private let lock = NSLock()
    private let formatter: DateFormatter

    private init() {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss.SSS"
        fmt.locale = Locale(identifier: "en_US_POSIX")
        formatter = fmt
    }

    func string(from date: Date) -> String {
        lock.lock()
        defer { lock.unlock() }
        return formatter.string(from: date)
    }
}

struct ProcessingLogEntry: Identifiable, Hashable, Sendable {
    let id = UUID()
    let date: Date
    let level: LogLevel
    let category: String
    let message: String
    let duration: Double?

    var formattedTime: String {
        CachedTimeFormatter.shared.string(from: date)
    }
}

struct OCRPreprocessOptions: Codable, Equatable, Hashable, Sendable {
    var enabled: Bool = false
    var grayscale: Bool = false
    var contrast: Bool = true
    var denoise: Bool = false
    var deskew: Bool = true

    var asJSONValue: JSONValue? {
        guard enabled else { return nil }
        return .object([
            "grayscale": .bool(grayscale),
            "contrast": .bool(contrast),
            "denoise": .bool(denoise),
            "deskew": .bool(deskew)
        ])
    }

    var cacheKey: String {
        guard enabled else { return "raw" }
        return "g\(grayscale ? 1 : 0)c\(contrast ? 1 : 0)d\(denoise ? 1 : 0)k\(deskew ? 1 : 0)"
    }
}

struct AppSettings: Codable, Equatable, Sendable {
    // AI
    var ai = AIConfig()

    // PDF processing
    var pythonExecutable: String = ""
    var pythonVirtualEnv: String = ""
    var preferredOCREngine: String = "hybrid"      // vision | hybrid | tesseract
    var ocrVerificationModel: String = ""         // optional oMLX OCR model (e.g. PaddleOCR-VL-1.8-bf16)
    var ocrLanguages: [String] = ["en-US"]
    var ocrDPI: Int = 300
    var ocrPreprocess = OCRPreprocessOptions()
    var renderDPI: Int = 120
    var outputQuality: Int = 92
    var compressionLevel: String = "lossless"
    var maxConcurrentTasks: Int = 1

    // Storage & privacy
    var workingDirectory: String = ""
    var tempRetentionDays: Int = 7
    var recordHistory: Bool = true
    var localOnlyNetworking: Bool = true
    var storeDocumentTextInLogs: Bool = false

    // Safety limits
    var maxPDFSizeMB: Int = 250
    var maxPageCount: Int = 500
    var maxImageMegapixels: Int = 100
    var maxDecompressedMB: Int = 512

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ai = (try? c.decode(AIConfig.self, forKey: .ai)) ?? AIConfig()
        pythonExecutable = (try? c.decode(String.self, forKey: .pythonExecutable)) ?? ""
        pythonVirtualEnv = (try? c.decode(String.self, forKey: .pythonVirtualEnv)) ?? ""
        preferredOCREngine = (try? c.decode(String.self, forKey: .preferredOCREngine)) ?? "hybrid"
        ocrVerificationModel = (try? c.decode(String.self, forKey: .ocrVerificationModel)) ?? ""
        ocrLanguages = (try? c.decode([String].self, forKey: .ocrLanguages)) ?? ["en-US"]
        ocrDPI = (try? c.decode(Int.self, forKey: .ocrDPI)) ?? 300
        ocrPreprocess = (try? c.decode(OCRPreprocessOptions.self, forKey: .ocrPreprocess)) ?? OCRPreprocessOptions()
        renderDPI = (try? c.decode(Int.self, forKey: .renderDPI)) ?? 120
        outputQuality = (try? c.decode(Int.self, forKey: .outputQuality)) ?? 92
        compressionLevel = (try? c.decode(String.self, forKey: .compressionLevel)) ?? "lossless"
        maxConcurrentTasks = (try? c.decode(Int.self, forKey: .maxConcurrentTasks)) ?? 1
        workingDirectory = (try? c.decode(String.self, forKey: .workingDirectory)) ?? ""
        tempRetentionDays = (try? c.decode(Int.self, forKey: .tempRetentionDays)) ?? 7
        recordHistory = (try? c.decode(Bool.self, forKey: .recordHistory)) ?? true
        localOnlyNetworking = (try? c.decode(Bool.self, forKey: .localOnlyNetworking)) ?? true
        storeDocumentTextInLogs = (try? c.decode(Bool.self, forKey: .storeDocumentTextInLogs)) ?? false
        maxPDFSizeMB = (try? c.decode(Int.self, forKey: .maxPDFSizeMB)) ?? 250
        maxPageCount = (try? c.decode(Int.self, forKey: .maxPageCount)) ?? 500
        maxImageMegapixels = (try? c.decode(Int.self, forKey: .maxImageMegapixels)) ?? 100
        maxDecompressedMB = (try? c.decode(Int.self, forKey: .maxDecompressedMB)) ?? 512
    }
}
