import Foundation

struct ProcessResult: Sendable {
    let exitCode: Int32
    let stdout: String
    let stderr: String
    let duration: Double
    let cancelled: Bool
    let timedOut: Bool
}

struct ProcessExecutionError: LocalizedError, Sendable {
    let executable: String
    let exitCode: Int32
    let stderr: String
    let stdout: String

    var errorDescription: String? {
        let detail = stderr.isEmpty ? stdout : stderr
        return "\(executable) exited with code \(exitCode): \(detail.suffix(600))"
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    func set() {
        lock.lock()
        flag = true
        lock.unlock()
    }

    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }
}

/// Resume-once bridge between a `Process` termination handler and the async
/// caller. The handler may fire before the continuation is installed.
private final class ExitBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Int32, Never>?
    private var status: Int32?

    func await(_ continuation: CheckedContinuation<Int32, Never>) {
        lock.lock()
        if let status {
            lock.unlock()
            continuation.resume(returning: status)
        } else {
            self.continuation = continuation
            lock.unlock()
        }
    }

    func finish(_ status: Int32) {
        lock.lock()
        let pending = continuation
        continuation = nil
        if pending == nil { self.status = status }
        lock.unlock()
        pending?.resume(returning: status)
    }
}

/// Executes command-line tools with an explicit argument array, bounded
/// concurrency, timeout, and cancellation. Never builds a shell string.
actor ProcessRunner {
    static let shared = ProcessRunner()

    private var maxConcurrent: Int = 2
    private var activeCount: Int = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []
    private var running: [UUID: Process] = [:]

    func setMaxConcurrent(_ limit: Int) {
        maxConcurrent = max(1, min(8, limit))
        drainWaiters()
    }

    private func acquireSlot() async throws {
        try Task.checkCancellation()
        if activeCount < maxConcurrent {
            activeCount += 1
            return
        }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if activeCount < maxConcurrent {
                    activeCount += 1
                    continuation.resume()
                } else {
                    waiters.append((waiterID, continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
    }

    private func cancelWaiter(id: UUID) {
        if let index = waiters.firstIndex(where: { $0.id == id }) {
            let entry = waiters.remove(at: index)
            entry.continuation.resume(throwing: CancellationError())
        }
    }

    private func releaseSlot() {
        activeCount = max(0, activeCount - 1)
        drainWaiters()
    }

    private func drainWaiters() {
        while activeCount < maxConcurrent, !waiters.isEmpty {
            let next = waiters.removeFirst()
            activeCount += 1
            next.continuation.resume()
        }
    }

    func run(executable: String,
             arguments: [String] = [],
             input: String? = nil,
             timeout: TimeInterval = 300,
             environment: [String: String]? = nil) async throws -> ProcessResult {
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            throw EngineFailure(code: "missing_executable",
                                message: "Executable not found: \(executable)",
                                details: nil)
        }

        try await acquireSlot()
        defer { releaseSlot() }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        env["PYTHONUNBUFFERED"] = "1"
        if let environment { env.merge(environment) { _, new in new } }
        process.environment = env

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        let stdinPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = stdinPipe

        let identifier = UUID()
        running[identifier] = process
        defer { running[identifier] = nil }

        let exitBox = ExitBox()
        process.terminationHandler = { finished in
            exitBox.finish(finished.terminationStatus)
        }

        let start = Date()
        do {
            try process.run()
        } catch {
            throw EngineFailure(code: "spawn_failed",
                                message: "Could not launch \(executable): \(error.localizedDescription)",
                                details: nil)
        }

        if let input, let data = input.data(using: .utf8) {
            stdinPipe.fileHandleForWriting.write(data)
        }
        try? stdinPipe.fileHandleForWriting.close()

        async let stdoutData = Self.readAll(stdoutPipe.fileHandleForReading)
        async let stderrData = Self.readAll(stderrPipe.fileHandleForReading)

        let timedOut = LockedFlag()
        let timeoutTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(max(0.1, timeout) * 1_000_000_000))
            if !Task.isCancelled, process.isRunning {
                timedOut.set()
                process.terminate()
            }
        }

        let exitCode: Int32 = await withTaskCancellationHandler {
            await withCheckedContinuation { exitBox.await($0) }
        } onCancel: {
            timeoutTask.cancel()
            if process.isRunning { process.terminate() }
        }

        timeoutTask.cancel()
        let output = await stdoutData
        let errorOutput = await stderrData
        let duration = Date().timeIntervalSince(start)
        let stdoutText = Self.decode(output)
        let stderrText = Self.decode(errorOutput)

        return ProcessResult(
            exitCode: exitCode,
            stdout: stdoutText,
            stderr: stderrText,
            duration: duration,
            cancelled: Task.isCancelled,
            timedOut: timedOut.value
        )
    }

    func cancelAll() {
        for process in running.values where process.isRunning {
            process.terminate()
        }
    }

    private static func readAll(_ handle: FileHandle) async -> Data {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let data = handle.readDataToEndOfFile()
                continuation.resume(returning: data)
            }
        }
    }

    /// Tool output is frequently not valid UTF-8 (Poppler and Tesseract both
    /// emit raw bytes); decode lossily instead of failing.
    private static func decode(_ data: Data) -> String {
        if let text = String(data: data, encoding: .utf8) { return text }
        if let text = String(data: data, encoding: .isoLatin1) { return text }
        return String(decoding: data, as: UTF8.self)
    }
}
