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
    @Published private(set) var usingLegacyVirtualEnv = false
    @Published private(set) var lastError: String?

    var missingRequired: [Dependency] {
        dependencies.filter {
            $0.required && ($0.status == .missing || $0.status == .error || $0.status == .outdated)
        }
    }

    var missingOptional: [Dependency] {
        dependencies.filter {
            !$0.required && ($0.status == .missing || $0.status == .error || $0.status == .outdated)
        }
    }

    var isReady: Bool { missingRequired.isEmpty }

    private let toolSpecs: [(name: String, required: Bool, hint: String, versionArgument: String)] = [
        ("qpdf", true, "brew install qpdf", "--version"),
        ("pdfinfo", true, "brew install poppler", "-v"),
        ("pdftotext", true, "brew install poppler", "-v"),
        ("pdfimages", false, "brew install poppler", "-v"),
        ("pdffonts", false, "brew install poppler", "-v"),
        ("pdftoppm", false, "brew install poppler", "-v"),
        ("pdftocairo", false, "brew install poppler", "-v"),
        ("pdfsig", false, "brew install poppler", "-v"),
        ("tesseract", true, "brew install tesseract", "--version"),
        ("ocrmypdf", false, "brew install ocrmypdf", "--version"),
        ("gs", false, "brew install ghostscript", "-version"),
        ("mutool", false, "brew install mupdf-tools", "-v"),
        ("magick", false, "brew install imagemagick", "-version")
    ]

    private let packageSpecs: [(name: String, label: String, required: Bool, hint: String)] = [
        ("pymupdf", "PyMuPDF", true, "Run Scripts/install_dependencies.sh"),
        ("pikepdf", "pikepdf", false, "Run Scripts/install_dependencies.sh"),
        ("pypdf", "pypdf", false, "Run Scripts/install_dependencies.sh"),
        ("pdfplumber", "pdfplumber", false, "Run Scripts/install_dependencies.sh"),
        ("PIL", "Pillow", true, "Run Scripts/install_dependencies.sh"),
        ("numpy", "NumPy", true, "Run Scripts/install_dependencies.sh"),
        ("reportlab", "ReportLab", false, "Run Scripts/install_dependencies.sh"),
        ("pydantic", "Pydantic", true, "Run Scripts/install_dependencies.sh"),
        ("jsonschema", "jsonschema", false, "Run Scripts/install_dependencies.sh"),
        ("num2words", "num2words", false, "Run Scripts/install_dependencies.sh"),
        ("fontTools", "fonttools", false, "Run Scripts/install_dependencies.sh"),
        ("cv2", "OpenCV", false, "Run Scripts/install_dependencies.sh --with-optional"),
        ("pytesseract", "pytesseract", false, "Run Scripts/install_dependencies.sh --with-optional"),
        ("skimage", "scikit-image", false, "Optional (OpenCV/NumPy SSIM fallback active). Run Scripts/install_dependencies.sh --with-optional")
    ]

    func refresh(pythonPreference: String?, virtualEnvPreference: String? = nil) async {
        guard !isChecking else { return }
        isChecking = true
        lastError = nil
        defer { isChecking = false; lastChecked = Date() }

        let python = PythonBridge.resolvePythonExecutable(preferred: pythonPreference,
                                                          virtualEnv: virtualEnvPreference)
        pythonExecutable = python
        engineAvailable = PythonBridge.resolveEngineScript() != nil
        let venv = PythonBridge.virtualEnvironmentStatus(customVenv: virtualEnvPreference)
        usingLegacyVirtualEnv = venv.isLegacy && python == venv.path

        var results: [Dependency] = []

        let pyExists = FileManager.default.isExecutableFile(atPath: python)
        let pyVer = pyExists ? await Self.pythonVersion(python) : nil
        let pyStatus: Status
        let pyHint: String
        if !pyExists {
            pyStatus = .missing
            pyHint = "Install with: brew install python@3.14"
        } else if pyVer == nil {
            pyStatus = .error
            pyHint = "Python executable failed to run (possibly broken after Homebrew upgrade). Re-run Scripts/install_dependencies.sh --recreate-venv"
        } else if let pyVer, !Self.isPythonSupported(pyVer) {
            pyStatus = .outdated
            pyHint = "Python 3.11 or newer is required (brew install python@3.14)."
        } else {
            pyStatus = .ready
            pyHint = "Install with: brew install python@3.14"
        }

        results.append(Dependency(
            id: "python", name: "Python 3", kind: "environment", required: true,
            path: python, version: pyVer, status: pyStatus, hint: pyHint
        ))

        results.append(Dependency(
            id: "engine", name: "PDF engine scripts", kind: "environment", required: true,
            path: PythonBridge.resolveEngineScript()?.path,
            version: engineAvailable ? "bundled" : nil,
            status: engineAvailable ? .ready : .missing,
            hint: "Reinstall the application; the Python engine resources are missing."
        ))

        let venvHealthy = venv.exists ? await PythonBridge.isVirtualEnvHealthy(pythonExecutable: venv.path) : false
        let venvStatus: Status
        let venvVersion: String?
        let venvHint: String
        if !venv.exists {
            venvStatus = .missing
            venvVersion = nil
            venvHint = "Run Scripts/install_dependencies.sh"
        } else if !venvHealthy {
            venvStatus = .error
            venvVersion = "broken"
            venvHint = "Virtual environment is broken (e.g. after a Homebrew Python upgrade). Run: Scripts/install_dependencies.sh --recreate-venv --yes"
            if lastError == nil {
                lastError = "Python virtual environment at \(venv.path) is broken and needs recreation."
            }
        } else {
            venvStatus = .ready
            venvVersion = venv.isCustom ? "custom" : (venv.isLegacy ? "legacy fallback" : "primary")
            venvHint = venv.isLegacy
                ? "Using existing legacy AIPDFEditor environment; run Scripts/install_dependencies.sh to migrate to AairaPDFStudio."
                : "Run Scripts/install_dependencies.sh"
        }
        results.append(Dependency(
            id: "venv", name: "Dedicated virtual environment", kind: "environment", required: true,
            path: venv.path, version: venvVersion,
            status: venvStatus,
            hint: venvHint
        ))

        for spec in toolSpecs {
            let path = Self.findTool(spec.name)
            let status: Status = path == nil ? .missing : .ready
            let version = path != nil ? await Self.version(of: path!, argument: spec.versionArgument) : nil
            results.append(Dependency(
                id: "tool:\(spec.name)", name: spec.name, kind: "tool", required: spec.required,
                path: path, version: version, status: status, hint: spec.hint
            ))
        }

        if engineAvailable,
           let doctor = try? await PythonBridge.shared.doctor(pythonExecutable: python) {
            if let packages = doctor["packages"]?.objectValue {
                for spec in packageSpecs {
                    let version = packages[spec.name]?.stringValue
                    let installed = version != nil && version != "null"
                    results.append(Dependency(
                        id: "package:\(spec.name)", name: spec.label, kind: "package",
                        required: spec.required, path: nil, version: version,
                        status: installed ? .ready : .missing,
                        hint: spec.hint
                    ))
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
                    hint: spec.hint
                ))
            }
        }

        dependencies = results.sorted { first, second in
            if first.kind != second.kind { return first.kind < second.kind }
            return first.name.localizedCaseInsensitiveCompare(second.name) == .orderedAscending
        }
    }

    nonisolated static func isPythonSupported(_ versionString: String, minimumMajor: Int = 3, minimumMinor: Int = 11) -> Bool {
        let digits = versionString.replacingOccurrences(of: "Python", with: "", options: .caseInsensitive)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = digits.split(separator: ".").compactMap { Int($0.prefix(while: \.isNumber)) }
        guard parts.count >= 2 else { return true }
        if parts[0] != minimumMajor { return parts[0] > minimumMajor }
        return parts[1] >= minimumMinor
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
