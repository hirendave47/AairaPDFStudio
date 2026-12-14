import CryptoKit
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
    var previewDirectory: URL { directory.appendingPathComponent("previews", isDirectory: true) }
}

/// Owns the private, job-scoped workspace used for every operation. Originals
/// are never opened for writing.
actor WorkspaceManager {
    static let shared = WorkspaceManager()

    private let manager = FileManager.default

    var rootDirectory: URL {
        PythonBridge.applicationSupportDirectory
    }

    var jobsDirectory: URL {
        rootDirectory.appendingPathComponent("jobs", isDirectory: true)
    }

    func prepare() throws {
        try manager.createDirectory(at: jobsDirectory, withIntermediateDirectories: true)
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
        let data = try JSONEncoder().encode(JSONValue.object(report))
        try data.write(to: job.reportURL, options: .atomic)
    }

    func cleanupOlderThan(days: Int) throws -> Int {
        guard days > 0, manager.fileExists(atPath: jobsDirectory.path) else { return 0 }
        let cutoff = Date().addingTimeInterval(-Double(days) * 86_400)
        var removed = 0
        for item in try manager.contentsOfDirectory(at: jobsDirectory,
                                                    includingPropertiesForKeys: [.contentModificationDateKey]) {
            let date = (try? item.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if date < cutoff {
                try? manager.removeItem(at: item)
                removed += 1
            }
        }
        return removed
    }

    func removeAllJobs() throws {
        guard manager.fileExists(atPath: jobsDirectory.path) else { return }
        for item in try manager.contentsOfDirectory(at: jobsDirectory, includingPropertiesForKeys: nil) {
            try? manager.removeItem(at: item)
        }
    }

    func diskUsage() -> Int {
        guard let enumerator = manager.enumerator(at: jobsDirectory,
                                                  includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total = 0
        for case let url as URL in enumerator {
            total += (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        }
        return total
    }
}
