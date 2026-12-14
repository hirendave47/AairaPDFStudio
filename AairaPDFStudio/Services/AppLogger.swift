import Foundation
import OSLog

/// Centralized, privacy-aware logging helper backed by Unified Logging (`os.Logger`).
enum AppLogger {
    private static let subsystem = "studio.aaira.pdfstudio"
    private static let lock = NSLock()
    private static var _storeDocumentText = false
    private static var loggers: [String: Logger] = [:]

    static var storeDocumentText: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _storeDocumentText
        }
        set {
            lock.lock()
            _storeDocumentText = newValue
            lock.unlock()
        }
    }

    private static func logger(for category: String) -> Logger {
        lock.lock()
        defer { lock.unlock() }
        if let existing = loggers[category] { return existing }
        let created = Logger(subsystem: subsystem, category: category)
        loggers[category] = created
        return created
    }

    static func log(_ level: LogLevel,
                    category: String,
                    message: String,
                    containsDocumentText: Bool = false) {
        let allowText = storeDocumentText
        let safe = sanitize(message, allowDocumentText: allowText || !containsDocumentText)
        let target = logger(for: category)
        switch level {
        case .debug:
            target.debug("\(safe, privacy: .public)")
        case .info:
            target.info("\(safe, privacy: .public)")
        case .success:
            target.notice("\(safe, privacy: .public)")
        case .warning:
            target.warning("\(safe, privacy: .public)")
        case .error:
            target.error("\(safe, privacy: .public)")
        }
    }

    /// Strips credentials, local user home usernames, and (unless opted in)
    /// embedded JSON document-text fields before writing logs or diagnostics.
    static func sanitize(_ text: String, allowDocumentText: Bool = false) -> String {
        var result = text

        // Redact Authorization bearer tokens and common API key shapes.
        let secretPatterns = [
            #"(?i)(bearer\s+)[A-Za-z0-9._\-]+"#,
            #"\bsk-[A-Za-z0-9_\-]{12,}\b"#
        ]
        for pattern in secretPatterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(result.startIndex..<result.endIndex, in: result)
                let template = pattern.contains("bearer") ? "$1<redacted>" : "<redacted-key>"
                result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: template)
            }
        }

        // Mask the local macOS username inside /Users/<name> paths.
        if let userRegex = try? NSRegularExpression(pattern: #"/Users/[^/\s"'\\]+"#) {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = userRegex.stringByReplacingMatches(in: result, range: range, withTemplate: "/Users/<redacted>")
        }

        if !allowDocumentText {
            let sensitiveKeys = [
                "target_text", "replacement_text", "page_texts", "header",
                "footer", "note", "notes", "content"
            ]
            for key in sensitiveKeys {
                let pattern = "\"\(key)\"\\s*:\\s*\"(?:[^\"\\\\]|\\\\.)*\""
                if let regex = try? NSRegularExpression(pattern: pattern) {
                    let range = NSRange(result.startIndex..<result.endIndex, in: result)
                    result = regex.stringByReplacingMatches(
                        in: result,
                        range: range,
                        withTemplate: "\"\(key)\":\"<redacted>\""
                    )
                }
            }
            if result.count > 1200 {
                result = String(result.prefix(1200)) + "… [truncated]"
            }
        }

        return result
    }
}
