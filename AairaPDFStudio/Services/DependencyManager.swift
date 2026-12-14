import Foundation

@MainActor
final class DependencyManager: ObservableObject {
    enum Status: String {
        case unknown, checking, ready, missing, outdated, error
    }

    struct Dependency: Identifiable, Hashable {
        let id: String
        let name: String
        let kind: String        // "tool" | "package" | "environment"
        let required: Bool
        var path: String?
        var version: String?
        var status: Status
        var hint: String?
    }

    @Published private(set) var dependencies: [Dependency] = []
    @Published private(set) var isChecking = false
    @Published private(set) var lastChecked: Date?
    @Published private(set) var pythonExecutable: String = ""
    @Published private(set) var engineAvailable = false
    @Published private(set) var lastError: String?

    var missingRequired: [Dependency] {
        dependencies.filter { $0.required && ($0.status == .missing || $0.status == .error) }
    }

    var missingOptional: [Dependency] {
        dependencies.filter { !$0.required && ($0.status == .missing || $0.status == .error) }
    }

    var isReady: Bool { missingRequired.isEmpty }

    private let toolSpecs: [(name: String, required: Bool, hint: String, versionArgument: String)] = [
        ("qpdf", true, "brew install qpdf", "--version"),
        ("pdfinfo", true, "brew install poppler", "-v"),
        ("pdftotext", true, "brew install poppler", "-v"),
        ("pdfimages", false, "brew install poppler", "-v"),
        ("pdftoppm", false, "brew install poppler", "-v"),
        ("pdfsig", false, "brew install poppler", "-v"),
        ("tesseract", true, "brew install tesseract", "--version"),
        ("ocrmypdf", false, "brew install ocrmypdf", "--version"),
        ("gs", false, "brew install ghostscript", "-version"),
        ("mutool", false, "brew install mupdf-tools", "-v"),
        ("magick", false, "brew install imagemagick", "-version")
    ]

    private let packageSpecs: [(name: String, label: String, required: Bool)] = [
        ("pymupdf", "PyMuPDF", true),
        ("pikepdf", "pikepdf", false),
        ("pypdf", "pypdf", false),
        ("pdfplumber", "pdfplumber", false),
        ("PIL", "Pillow", true),
        ("numpy", "NumPy", true),
        ("reportlab", "ReportLab", false),
        ("pydantic", "Pydantic", true),
        ("jsonschema", "jsonschema", false),
        ("num2words", "num2words", false),
        ("fontTools", "fonttools", false)
    ]

    func refresh(pythonPreference: String?) async {
        guard !isChecking else { return }
        isChecking = true
        lastError = nil
        defer { isChecking = false; lastChecked = Date() }

        let python = PythonBridge.resolvePythonExecutable(preferred: pythonPreference)
        pythonExecutable = python
        engineAvailable = PythonBridge.resolveEngineScript() != nil

        var results: [Dependency] = []

        results.append(Dependency(
            id: "python", name: "Python 3", kind: "environment", required: true,
            path: python,
            version: await Self.pythonVersion(python),
            status: FileManager.default.isExecutableFile(atPath: python) ? .ready : .missing,
            hint: "Install with: brew install python"))

        results.append(Dependency(
            id: "engine", name: "PDF engine scripts", kind: "environment", required: true,
            path: PythonBridge.resolveEngineScript()?.path,
            version: engineAvailable ? "bundled" : nil,
            status: engineAvailable ? .ready : .missing,
            hint: "Reinstall the application; the Python engine resources are missing."))

        results.append(Dependency(
            id: "venv", name: "Dedicated virtual environment", kind: "environment", required: true,
            path: PythonBridge.defaultVirtualEnvironmentPython.path,
            version: nil,
            status: FileManager.default.isExecutableFile(atPath: PythonBridge.defaultVirtualEnvironmentPython.path)
                ? .ready : .missing,
            hint: "Run Scripts/install_dependencies.sh"))

        for spec in toolSpecs {
            let path = Self.findTool(spec.name)
            var status: Status = path == nil ? .missing : .ready
            var version: String?
            if let path {
                version = await Self.version(of: path, argument: spec.versionArgument)
            }
            if path == nil { status = .missing }
            results.append(Dependency(
                id: "tool:\(spec.name)", name: spec.name, kind: "tool", required: spec.required,
                path: path, version: version, status: status, hint: spec.hint))
        }

        if engineAvailable,
           let doctor = try? await PythonBridge.shared.doctor(pythonExecutable: python) {
            if let packages = doctor["packages"]?.objectValue {
                for spec in packageSpecs {
                    let versionValue = packages[spec.name]
                    let version = versionValue?.stringValue
                    let installed = version != nil && version != "null"
                    results.append(Dependency(
                        id: "package:\(spec.name)", name: spec.label, kind: "package",
                        required: spec.required, path: nil, version: version,
                        status: installed ? .ready : .missing,
                        hint: "Run Scripts/install_dependencies.sh"))
                }
            }
            if let tools = doctor["tools"]?.objectValue {
                for index in results.indices where results[index].kind == "tool" {
                    let name = results[index].name
                    if let info = tools[name], info["available"]?.boolValue == true,
                       let version = info["version"]?.stringValue, !version.isEmpty {
                        results[index].version = version
                        results[index].path = info["path"]?.stringValue
                        results[index].status = .ready
                    }
                }
            }
        } else if engineAvailable {
            lastError = "The PDF engine did not respond to a dependency check."
            for spec in packageSpecs {
                results.append(Dependency(
                    id: "package:\(spec.name)", name: spec.label, kind: "package",
                    required: spec.required, path: nil, version: nil, status: .unknown,
                    hint: "Run Scripts/install_dependencies.sh"))
            }
        }

        dependencies = results.sorted { first, second in
            if first.kind != second.kind { return first.kind < second.kind }
            return first.name.localizedCaseInsensitiveCompare(second.name) == .orderedAscending
        }
    }

    private static func findTool(_ name: String) -> String? {
        let candidates = ["/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)",
                          "/usr/bin/\(name)", "/bin/\(name)"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private static func version(of executable: String, argument: String) async -> String? {
        guard let result = try? await ProcessRunner.shared.run(
            executable: executable, arguments: [argument], timeout: 15) else { return nil }
        let text = result.stdout.isEmpty ? result.stderr : result.stdout
        return text.split(separator: "\n").first.map(String.init)?.trimmingCharacters(in: .whitespaces)
    }

    private static func pythonVersion(_ python: String) async -> String? {
        guard let result = try? await ProcessRunner.shared.run(
            executable: python, arguments: ["--version"], timeout: 15) else { return nil }
        return (result.stdout + result.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
