import CryptoKit
import Darwin
import Foundation

struct DocumentIntegrityService {
    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while autoreleasepool(invoking: {
            let chunk = try? handle.read(upToCount: 1024 * 1024)
            if let chunk, !chunk.isEmpty {
                hasher.update(data: chunk)
                return true
            }
            return false
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func matches(_ first: URL, _ second: URL) -> Bool {
        guard let a = try? sha256(of: first), let b = try? sha256(of: second) else { return false }
        return a == b
    }
}

struct WorkspaceJob: Identifiable, Sendable {
    let id: UUID
    let sourceURL: URL
    let directory: URL
    let createdAt: Date

    var outputURL: URL { directory.appendingPathComponent("modified.pdf") }
    var planURL: URL { directory.appendingPathComponent("plan.json") }
    var reportURL: URL { directory.appendingPathComponent("report.json") }
    var ocrSidecarURL: URL { directory.appendingPathComponent("ocr-sidecar.json") }
    var previewDirectory: URL { directory.appendingPathComponent("previews", isDirectory: true) }
}

/// Owns the private, job-scoped workspace and SHA-256 caches. Originals are
/// never opened for writing.
actor WorkspaceManager {
    static let shared = WorkspaceManager()

    private let manager = FileManager.default
    private var customRootPath: String = ""

    func configure(workingDirectory: String) {
        customRootPath = workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var rootDirectory: URL {
        if let expanded = PythonBridge.expandPath(customRootPath) {
            return URL(fileURLWithPath: expanded, isDirectory: true)
        }
        return PythonBridge.applicationSupportDirectory
    }

    var jobsDirectory: URL {
        rootDirectory.appendingPathComponent("jobs", isDirectory: true)
    }

    var cachesDirectory: URL {
        rootDirectory.appendingPathComponent("caches", isDirectory: true)
    }

    var inspectionCacheDirectory: URL {
        cachesDirectory.appendingPathComponent("inspect", isDirectory: true)
    }

    var ocrCacheDirectory: URL {
        cachesDirectory.appendingPathComponent("ocr", isDirectory: true)
    }

    func prepare() throws {
        try manager.createDirectory(at: jobsDirectory, withIntermediateDirectories: true)
        try manager.createDirectory(at: inspectionCacheDirectory, withIntermediateDirectories: true)
        try manager.createDirectory(at: ocrCacheDirectory, withIntermediateDirectories: true)
    }

    func createJob(sourceURL: URL) throws -> WorkspaceJob {
        try prepare()
        let id = UUID()
        let directory = jobsDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        try manager.createDirectory(at: directory.appendingPathComponent("previews"),
                                    withIntermediateDirectories: true)
        return WorkspaceJob(id: id, sourceURL: sourceURL, directory: directory, createdAt: Date())
    }

    func writePlan(_ plan: ModificationPlan, to job: WorkspaceJob) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(plan)
        try data.write(to: job.planURL, options: .atomic)
    }

    func writeReport(_ report: [String: JSONValue], to job: WorkspaceJob) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(JSONValue.object(report))
        try data.write(to: job.reportURL, options: .atomic)
    }

    /// Encodes cached OCR results (upright top-left PDF point rectangles) into the compact
    /// sidecar JSON schema read by Python's `ocr_engine.load_ocr_sidecar`.
    nonisolated static func encodeOCRSidecarData(_ ocr: [Int: OCRPageResult]) throws -> Data {
        var pages: [String: Any] = [:]
        for (pageNumber, result) in ocr where !result.lines.isEmpty {
            let encodedLines: [[String: Any]] = result.lines.map { line in
                let rect = [
                    round(line.rect.minX * 100) / 100,
                    round(line.rect.minY * 100) / 100,
                    round(line.rect.maxX * 100) / 100,
                    round(line.rect.maxY * 100) / 100
                ]
                let encodedWords: [[String: Any]] = line.words.map { word in
                    [
                        "text": word.text,
                        "rect": [
                            round(word.rect.minX * 100) / 100,
                            round(word.rect.minY * 100) / 100,
                            round(word.rect.maxX * 100) / 100,
                            round(word.rect.maxY * 100) / 100
                        ],
                        "confidence": round(word.confidence * 1000) / 1000
                    ]
                }
                return [
                    "text": line.text,
                    "rect": rect,
                    "confidence": round(line.confidence * 1000) / 1000,
                    "words": encodedWords
                ]
            }
            pages[String(pageNumber)] = [
                "engine": result.engine,
                "average_confidence": round(result.averageConfidence * 1000) / 1000,
                "lines": encodedLines
            ]
        }
        return try JSONSerialization.data(withJSONObject: ["pages": pages], options: [.sortedKeys])
    }

    @discardableResult
    func writeOCRSidecar(_ ocr: [Int: OCRPageResult], to job: WorkspaceJob) throws -> URL? {
        guard ocr.values.contains(where: { !$0.lines.isEmpty }) else { return nil }
        let data = try Self.encodeOCRSidecarData(ocr)
        try data.write(to: job.ocrSidecarURL, options: .atomic)
        return job.ocrSidecarURL
    }

    // MARK: - SHA-256 inspection & OCR caches

    private func safeKey(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        return raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }.reduce(into: "") { $0.append($1) }
    }

    func cachedInspection(sha256: String, expectedPath: String, expectedSize: Int) -> PDFDocumentInfo? {
        let url = inspectionCacheDirectory.appendingPathComponent("\(safeKey(sha256)).json")
        guard let data = try? Data(contentsOf: url),
              let info = try? JSONDecoder().decode(PDFDocumentInfo.self, from: data),
              info.sha256 == sha256,
              info.fileSize == expectedSize,
              info.path == expectedPath else {
            return nil
        }
        return info
    }

    func saveInspection(_ info: PDFDocumentInfo) {
        try? manager.createDirectory(at: inspectionCacheDirectory, withIntermediateDirectories: true)
        let url = inspectionCacheDirectory.appendingPathComponent("\(safeKey(info.sha256)).json")
        if let data = try? JSONEncoder().encode(info) {
            try? data.write(to: url, options: .atomic)
        }
    }

    func cachedOCR(sha256: String,
                   page: Int,
                   engine: String,
                   dpi: Int,
                   languageKey: String,
                   preprocessKey: String) -> OCRPageResult? {
        let name = "\(safeKey(sha256))-p\(page)-\(safeKey(engine))-\(dpi)-\(safeKey(languageKey))-\(safeKey(preprocessKey)).json"
        let url = ocrCacheDirectory.appendingPathComponent(name)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(OCRPageResult.self, from: data)
    }

    func saveOCR(_ result: OCRPageResult,
                 sha256: String,
                 engine: String,
                 dpi: Int,
                 languageKey: String,
                 preprocessKey: String) {
        try? manager.createDirectory(at: ocrCacheDirectory, withIntermediateDirectories: true)
        let name = "\(safeKey(sha256))-p\(result.page)-\(safeKey(engine))-\(dpi)-\(safeKey(languageKey))-\(safeKey(preprocessKey)).json"
        let url = ocrCacheDirectory.appendingPathComponent(name)
        if let data = try? JSONEncoder().encode(result) {
            try? data.write(to: url, options: .atomic)
        }
    }

    // MARK: - Maintenance & resource monitoring

    func availableDiskBytes() -> Int64? {
        let probe = manager.fileExists(atPath: rootDirectory.path)
            ? rootDirectory
            : rootDirectory.deletingLastPathComponent()
        guard let values = try? probe.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey
        ]) else { return nil }
        if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 {
            return important
        }
        if let standard = values.volumeAvailableCapacity {
            return Int64(standard)
        }
        return nil
    }

    nonisolated static func currentMemoryMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
        let kerr = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), rebound, &count)
            }
        }
        guard kerr == KERN_SUCCESS else { return 0 }
        return Double(info.resident_size) / 1_048_576.0
    }

    func cleanupOlderThan(days: Int) throws -> Int {
        guard days > 0 else { return 0 }
        let cutoff = Date().addingTimeInterval(-Double(days) * 86_400)
        var removed = 0
        for folder in [jobsDirectory, inspectionCacheDirectory, ocrCacheDirectory] where manager.fileExists(atPath: folder.path) {
            for item in try manager.contentsOfDirectory(at: folder,
                                                        includingPropertiesForKeys: [.contentModificationDateKey]) {
                let date = (try? item.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                if date < cutoff {
                    try? manager.removeItem(at: item)
                    removed += 1
                }
            }
        }
        return removed
    }

    func removeAllJobs() throws {
        for folder in [jobsDirectory, cachesDirectory] where manager.fileExists(atPath: folder.path) {
            for item in try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
                try? manager.removeItem(at: item)
            }
        }
    }

    func diskUsage() -> Int {
        var total = 0
        for folder in [jobsDirectory, cachesDirectory] {
            guard let enumerator = manager.enumerator(at: folder,
                                                      includingPropertiesForKeys: [.fileSizeKey]) else { continue }
            for case let url as URL in enumerator {
                total += (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            }
        }
        return total
    }
}
