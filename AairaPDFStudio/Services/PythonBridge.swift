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
        return base.appendingPathComponent("AIPDFEditor", isDirectory: true)
    }

    static var defaultVirtualEnvironmentPython: URL {
        applicationSupportDirectory.appendingPathComponent("python-env/bin/python")
    }

    static func resolvePythonExecutable(preferred: String?) -> String {
        let candidates = [
            preferred,
            defaultVirtualEnvironmentPython.path,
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
        let installed = applicationSupportDirectory.appendingPathComponent("engine/main.py")
        if manager.fileExists(atPath: installed.path) { return installed }
        return nil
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
            environment: ["PYTHONIOENCODING": "utf-8", "PYTHONDONTWRITEBYTECODE": "1"]
        )
        FileHandle.standardError.write(Data("[engine] request=\(json.prefix(600))\n[engine] stderr=\(result.stderr.suffix(900))\n".utf8))

        if result.timedOut {
            throw EngineFailure(code: "timeout",
                                message: "The PDF engine timed out after \(Int(timeout))s.",
                                details: nil)
        }
        guard let data = result.stdout.data(using: .utf8), !data.isEmpty else {
            throw EngineFailure(code: "engine_crashed",
                                message: "The PDF engine returned no output.",
                                details: result.stderr.suffix(1200).description)
        }

        let envelope: EngineResponse
        do {
            envelope = try decoder.decode(EngineResponse.self, from: data)
        } catch {
            throw EngineFailure(code: "invalid_engine_response",
                                message: "Could not decode the PDF engine response.",
                                details: String(data: data, encoding: .utf8)?.suffix(800).description)
        }

        if !envelope.ok {
            if let engineError = envelope.error {
                throw EngineFailure(code: engineError.code,
                                    message: engineError.message,
                                    details: engineError.details?.stringValue)
            }
            throw EngineFailure(code: "engine_error", message: "The PDF engine reported a failure.",
                                details: result.stderr.suffix(1000).description)
        }
        return envelope.data ?? .null
    }

    /// Decodes an engine payload into a typed model.
    ///
    /// Two passes are required because some models rely on the automatic
    /// `.convertFromSnakeCase` transformation while others (validation,
    /// comparison, execution reports) declare explicit snake-case coding keys.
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

    func inspect(pdf: String, pythonExecutable: String) async throws -> PDFDocumentInfo {
        let value = try await call(command: "inspect", pdf: pdf,
                                   args: ["include_text": .bool(true)],
                                   pythonExecutable: pythonExecutable)
        return try decode(PDFDocumentInfo.self, from: value)
    }

    func doctor(pythonExecutable: String) async throws -> JSONValue {
        try await call(command: "doctor", pythonExecutable: pythonExecutable, timeout: 60)
    }

    func catalog(pythonExecutable: String) async throws -> JSONValue {
        try await call(command: "catalog", pythonExecutable: pythonExecutable, timeout: 60)
    }
}
