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

/// Executes command-line tools with an explicit argument array, timeout and
/// cancellation. Never builds a shell string and never interprets documents.
actor ProcessRunner {
    static let shared = ProcessRunner()

    private var running: [UUID: Process] = [:]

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

        // `Process.waitUntilExit()` can block forever when a very fast child
        // exits before the wait is installed on a background queue. A
        // termination handler installed *before* `run()` cannot miss the exit.
        let exitBox = ExitBox()
        process.terminationHandler = { finished in
            exitBox.finish(finished.terminationStatus)
        }

        let start = Date()
        do {
            try process.run()
        } catch {
            running[identifier] = nil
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

        var timedOut = false
        let timeoutTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(max(0.1, timeout) * 1_000_000_000))
            if !Task.isCancelled, process.isRunning {
                timedOut = true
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
            timedOut: timedOut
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
