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

struct ProcessingLogEntry: Identifiable, Hashable, Sendable {
    let id = UUID()
    let date: Date
    let level: LogLevel
    let category: String
    let message: String
    let duration: Double?

    var formattedTime: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter.string(from: date)
    }
}

struct AppSettings: Codable, Equatable, Sendable {
    // AI
    var ai = AIConfig()

    // PDF processing
    var pythonExecutable: String = ""
    var preferredOCREngine: String = "vision"      // vision | tesseract
    var ocrLanguages: [String] = ["en-US"]
    var ocrDPI: Int = 300
    var renderDPI: Int = 120
    var outputQuality: Int = 92
    var compressionLevel: String = "lossless"
    var maxConcurrentTasks: Int = 2

    // Storage
    var workingDirectory: String = ""
    var tempRetentionDays: Int = 7
    var recordHistory: Bool = true
    var localOnlyNetworking: Bool = true
    var storeDocumentTextInLogs: Bool = false
    var maxPDFSizeMB: Int = 250
    var maxPageCount: Int = 500
}
