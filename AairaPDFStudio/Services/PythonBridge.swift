import Foundation

/// JSON-over-stdio bridge to the deterministic Python PDF engine.
actor PythonBridge {
    static let shared = PythonBridge()

    struct EngineRequest: Encodable {
        let command: String
        var pdf: String?
        var output: String?
        var args: [String: JSONValue]?
        let requestID = UUID().uuidString
    }

    struct EngineResponse: Decodable {
        let ok: Bool
        let command: String?
        let data: JSONValue?
        let error: EngineErrorPayload?
        let durationMS: Double?

        enum CodingKeys: String, CodingKey {
            case ok, command, data, error
            case durationMS = "duration_ms"
        }
    }

    struct EngineErrorPayload: Decodable {
        let code: String
        let message: String
        let details: JSONValue?
    }

    struct VirtualEnvStatus: Sendable {
        let path: String
        let exists: Bool
        let isLegacy: Bool
        let isCustom: Bool
    }

    private let decoder: JSONDecoder
    private let encoder: JSONEncoder

    init() {
        decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.sortedKeys]
    }

    // MARK: - Backend discovery

    static var applicationSupportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("AairaPDFStudio", isDirectory: true)
    }

    static var legacyApplicationSupportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("AIPDFEditor", isDirectory: true)
    }

    static var defaultVirtualEnvironmentDirectory: URL {
        applicationSupportDirectory.appendingPathComponent("python-env", isDirectory: true)
    }

    static var defaultVirtualEnvironmentPython: URL {
        defaultVirtualEnvironmentDirectory.appendingPathComponent("bin/python")
    }

    static var legacyVirtualEnvironmentPython: URL {
        legacyApplicationSupportDirectory.appendingPathComponent("python-env/bin/python")
    }

    static func expandPath(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return (trimmed as NSString).expandingTildeInPath
    }

    static func pythonInsideVirtualEnv(_ rawVenv: String?) -> String? {
        guard let expanded = expandPath(rawVenv) else { return nil }
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), !isDir.boolValue {
            return expanded
        }
        return URL(fileURLWithPath: expanded, isDirectory: true)
            .appendingPathComponent("bin/python").path
    }

    static func virtualEnvironmentStatus(customVenv: String? = nil) -> VirtualEnvStatus {
        let fm = FileManager.default
        if let customPython = pythonInsideVirtualEnv(customVenv) {
            return VirtualEnvStatus(
                path: customPython,
                exists: fm.isExecutableFile(atPath: customPython),
                isLegacy: false,
                isCustom: true
            )
        }
        let primary = defaultVirtualEnvironmentPython.path
        if fm.isExecutableFile(atPath: primary) {
            return VirtualEnvStatus(path: primary, exists: true, isLegacy: false, isCustom: false)
        }
        let legacy = legacyVirtualEnvironmentPython.path
        if fm.isExecutableFile(atPath: legacy) {
            return VirtualEnvStatus(path: legacy, exists: true, isLegacy: true, isCustom: false)
        }
        return VirtualEnvStatus(path: primary, exists: false, isLegacy: false, isCustom: false)
    }

    static func resolvePythonExecutable(preferred: String?, virtualEnv: String? = nil) -> String {
        let candidates = [
            expandPath(preferred),
            pythonInsideVirtualEnv(virtualEnv),
            defaultVirtualEnvironmentPython.path,
            legacyVirtualEnvironmentPython.path,
            "/opt/homebrew/bin/python3",
            "/usr/local/bin/python3",
            "/usr/bin/python3"
        ].compactMap { $0 }.filter { !$0.isEmpty }
        for candidate in candidates where FileManager.default.isExecutableFile(atPath: candidate) {
            return candidate
        }
        return "/usr/bin/python3"
    }

    static func resolveEngineScript() -> URL? {
        let manager = FileManager.default
        if let bundled = Bundle.main.url(forResource: "main", withExtension: "py", subdirectory: "Python") {
            return bundled
        }
        if let resourceRoot = Bundle.main.resourceURL {
            let direct = resourceRoot.appendingPathComponent("Python/main.py")
            if manager.fileExists(atPath: direct.path) { return direct }
        }
        if let flat = Bundle.main.url(forResource: "main", withExtension: "py") {
            return flat
        }
        for dir in [applicationSupportDirectory, legacyApplicationSupportDirectory] {
            let installed = dir.appendingPathComponent("engine/main.py")
            if manager.fileExists(atPath: installed.path) { return installed }
        }
        return nil
    }

    /// Builds a deterministic subprocess environment that prepends the active
    /// Python executable's bin directory (e.g. `<venv>/bin`) to `PATH`.
    static func pythonEnvironment(for pythonExecutable: String) -> [String: String] {
        let execURL = URL(fileURLWithPath: pythonExecutable)
        let binDir = execURL.deletingLastPathComponent().path
        var pathComponents: [String] = []
        if !binDir.isEmpty {
            pathComponents.append(binDir)
        }
        pathComponents.append(contentsOf: [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin"
        ])
        var env: [String: String] = [
            "PATH": pathComponents.joined(separator: ":"),
            "PYTHONIOENCODING": "utf-8",
            "PYTHONDONTWRITEBYTECODE": "1"
        ]
        let venvRoot = execURL.deletingLastPathComponent().deletingLastPathComponent()
        let pyvenvCfg = venvRoot.appendingPathComponent("pyvenv.cfg").path
        if FileManager.default.fileExists(atPath: pyvenvCfg) {
            env["VIRTUAL_ENV"] = venvRoot.path
        }
        return env
    }

    static func isVirtualEnvHealthy(pythonExecutable: String) async -> Bool {
        guard FileManager.default.isExecutableFile(atPath: pythonExecutable) else { return false }
        let result = try? await ProcessRunner.shared.run(
            executable: pythonExecutable,
            arguments: ["-c", "import sys, encodings; assert sys.version_info >= (3, 11)"],
            timeout: 10,
            environment: pythonEnvironment(for: pythonExecutable)
        )
        return result?.exitCode == 0 && result?.timedOut == false && result?.cancelled == false
    }

    // MARK: - Requests

    func call(command: String,
              pdf: String? = nil,
              output: String? = nil,
              args: [String: JSONValue]? = nil,
              pythonExecutable: String,
              timeout: TimeInterval = 300) async throws -> JSONValue {
        guard let script = Self.resolveEngineScript() else {
            throw EngineFailure(code: "missing_engine",
                                message: "The PDF engine script could not be located inside the app bundle.",
                                details: nil)
        }
        let payload = EngineRequest(command: command, pdf: pdf, output: output, args: args)
        let json: String
        do {
            let data = try encoder.encode(payload)
            guard let text = String(data: data, encoding: .utf8) else {
                throw EngineFailure(code: "encode_failed", message: "Could not encode request", details: nil)
            }
            json = text
        } catch {
            throw EngineFailure(code: "encode_failed", message: error.localizedDescription, details: nil)
        }

        let result = try await ProcessRunner.shared.run(
            executable: pythonExecutable,
            arguments: [script.path],
            input: json,
            timeout: timeout,
            environment: Self.pythonEnvironment(for: pythonExecutable)
        )

        AppLogger.log(
            .debug,
            category: "Engine",
            message: "command=\(command) exit=\(result.exitCode) duration=\(String(format: "%.2fs", result.duration)) stderr=\(result.stderr.suffix(500))",
            containsDocumentText: true
        )

        if result.cancelled {
            throw CancellationError()
        }
        if result.timedOut {
            throw EngineFailure(code: "timeout",
                                message: "The PDF engine timed out after \(Int(timeout))s.",
                                details: nil)
        }
        guard let data = result.stdout.data(using: .utf8), !data.isEmpty else {
            throw EngineFailure(code: "engine_crashed",
                                message: "The PDF engine returned no output.",
                                details: AppLogger.sanitize(String(result.stderr.suffix(1000)),
                                                            allowDocumentText: AppLogger.storeDocumentText))
        }

        let envelope: EngineResponse
        do {
            envelope = try decoder.decode(EngineResponse.self, from: data)
        } catch {
            throw EngineFailure(code: "invalid_engine_response",
                                message: "Could not decode the PDF engine response.",
                                details: AppLogger.sanitize(String(data: data, encoding: .utf8)?.suffix(800).description ?? "",
                                                            allowDocumentText: AppLogger.storeDocumentText))
        }

        if !envelope.ok {
            if let engineError = envelope.error {
                let detailsText: String?
                if let raw = engineError.details {
                    let rendered = raw.stringValue ?? raw.displayString
                    detailsText = rendered.isEmpty ? nil : rendered
                } else {
                    detailsText = nil
                }
                throw EngineFailure(code: engineError.code,
                                    message: engineError.message,
                                    details: detailsText)
            }
            throw EngineFailure(code: "engine_error",
                                message: "The PDF engine reported a failure.",
                                details: AppLogger.sanitize(String(result.stderr.suffix(800)),
                                                            allowDocumentText: AppLogger.storeDocumentText))
        }
        return envelope.data ?? .null
    }

    nonisolated func decode<T: Decodable>(_ type: T.Type, from value: JSONValue) throws -> T {
        let data = try JSONEncoder().encode(value)
        let camel = JSONDecoder()
        camel.keyDecodingStrategy = .convertFromSnakeCase
        if let decoded = try? camel.decode(T.self, from: data) {
            return decoded
        }
        let plain = JSONDecoder()
        return try plain.decode(T.self, from: data)
    }

    func inspect(pdf: String,
                 pythonExecutable: String,
                 maxPDFBytes: Int? = nil,
                 maxPageCount: Int? = nil,
                 runSecondary: Bool = true) async throws -> PDFDocumentInfo {
        var args: [String: JSONValue] = [
            "include_text": .bool(true),
            "run_secondary": .bool(runSecondary)
        ]
        if let maxPDFBytes, maxPDFBytes > 0 { args["max_pdf_bytes"] = .int(maxPDFBytes) }
        if let maxPageCount, maxPageCount > 0 { args["max_page_count"] = .int(maxPageCount) }
        let value = try await call(command: "inspect", pdf: pdf, args: args, pythonExecutable: pythonExecutable)
        return try decode(PDFDocumentInfo.self, from: value)
    }

    func validatePlan(_ plan: ModificationPlan,
                      pageCount: Int,
                      allowUserPaths: Bool = false,
                      pythonExecutable: String) async throws -> JSONValue {
        let data = try encoder.encode(plan)
        let planValue = try JSONDecoder().decode(JSONValue.self, from: data)
        return try await call(
            command: "validate_plan",
            args: [
                "plan": planValue,
                "page_count": .int(pageCount),
                "allow_user_paths": .bool(allowUserPaths)
            ],
            pythonExecutable: pythonExecutable,
            timeout: 30
        )
    }

    func extractTables(pdf: String,
                       pages: PageSpec? = nil,
                       pythonExecutable: String) async throws -> JSONValue {
        var args: [String: JSONValue] = [:]
        if let pages {
            let data = try encoder.encode(pages)
            args["pages"] = try JSONDecoder().decode(JSONValue.self, from: data)
        }
        return try await call(command: "extract_tables", pdf: pdf, args: args, pythonExecutable: pythonExecutable)
    }

    func calculate(_ args: [String: JSONValue],
                   pythonExecutable: String) async throws -> JSONValue {
        try await call(command: "calc", args: args, pythonExecutable: pythonExecutable, timeout: 30)
    }

    func doctor(pythonExecutable: String) async throws -> JSONValue {
        try await call(command: "doctor", pythonExecutable: pythonExecutable, timeout: 60)
    }

    func catalog(pythonExecutable: String) async throws -> JSONValue {
        try await call(command: "catalog", pythonExecutable: pythonExecutable, timeout: 60)
    }
}
