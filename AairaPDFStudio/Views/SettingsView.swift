import AppKit
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var state: AppState
    @State private var cacheBytes: Int = 0
    @State private var workspacePath: String = PythonBridge.applicationSupportDirectory.path

    var body: some View {
        TabView {
            AISettingsTab()
                .tabItem { Label("AI", systemImage: "brain") }
            PDFSettingsTab()
                .tabItem { Label("PDF", systemImage: "doc.richtext") }
            DependencySettingsTab()
                .tabItem { Label("Dependencies", systemImage: "shippingbox") }
            StorageSettingsTab(cacheBytes: $cacheBytes, workspacePath: $workspacePath)
                .tabItem { Label("Storage", systemImage: "internaldrive") }
        }
        .frame(width: 650, height: 570)
        .task {
            await refreshWorkspaceStats()
        }
    }

    private func refreshWorkspaceStats() async {
        await WorkspaceManager.shared.configure(workingDirectory: state.settings.workingDirectory)
        workspacePath = await WorkspaceManager.shared.rootDirectory.path
        cacheBytes = await WorkspaceManager.shared.diskUsage()
    }
}

// MARK: - AI

private struct AISettingsTab: View {
    @EnvironmentObject private var state: AppState

    private func aiBinding<T>(_ keyPath: WritableKeyPath<AIConfig, T>) -> Binding<T> {
        Binding(get: { state.settings.ai[keyPath: keyPath] },
                set: { state.settingsStore.settings.ai[keyPath: keyPath] = $0 })
    }

    var body: some View {
        Form {
            Section("oMLX server") {
                TextField("Base URL", text: aiBinding(\.baseURLString))
                    .textFieldStyle(.roundedBorder)
                HStack {
                    SecureField("API key (optional)", text: aiBinding(\.apiKey))
                    Button("Clear") { aiBinding(\.apiKey).wrappedValue = "" }
                }
                HStack {
                    Button("Test connection") {
                        Task { await state.refreshModels() }
                    }
                    Spacer()
                    connectionLabel
                }
            }

            Section("Models") {
                HStack {
                    Picker("Reasoning model", selection: aiBinding(\.reasoningModel)) {
                        let current = state.settings.ai.reasoningModel
                        if state.aiModels.isEmpty || (!current.isEmpty && !state.aiModels.contains(where: { $0.id == current })) {
                            Text(current.isEmpty ? "None selected" : current).tag(current)
                        }
                        ForEach(state.aiModels) { model in
                            Text(model.id).tag(model.id)
                        }
                    }
                    Button {
                        Task { await state.refreshModels() }
                    } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Refresh models")
                }
                Picker("Vision model", selection: Binding(
                    get: { state.settings.ai.visionModel },
                    set: { state.setVisionModel($0) }
                )) {
                    let visionModels = state.aiModels.filter(\.isVisionCapable)
                    let otherModels = state.aiModels.filter { !$0.isVisionCapable }
                    let current = state.settings.ai.visionModel
                    Text("None").tag("")
                    if !current.isEmpty && !state.aiModels.contains(where: { $0.id == current }) {
                        Text(current).tag(current)
                    }
                    if !visionModels.isEmpty {
                        Divider()
                        ForEach(visionModels) { model in
                            Text(model.id).tag(model.id)
                        }
                    }
                    if !otherModels.isEmpty {
                        Divider()
                        ForEach(otherModels) { model in
                            Text(model.id).tag(model.id)
                        }
                    }
                }
                if let model = state.aiModels.first(where: { $0.id == state.settings.ai.reasoningModel }) {
                    Text("\(model.contextLabel) · \(model.modelType ?? "unknown type")")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }

            Section("Generation") {
                LabeledContent("Temperature") {
                    HStack {
                        Slider(value: aiBinding(\.temperature), in: 0...1, step: 0.05)
                            .frame(width: 160)
                        Text(String(format: "%.2f", state.settings.ai.temperature))
                            .font(.caption.monospacedDigit())
                            .frame(width: 36)
                    }
                }
                Stepper("Maximum output tokens: \(state.settings.ai.maxTokens)",
                        value: aiBinding(\.maxTokens), in: 512...16384, step: 512)
                Stepper("Context length: \(state.settings.ai.contextLength)",
                        value: aiBinding(\.contextLength), in: 2048...131072, step: 2048)
                Stepper("Request timeout: \(Int(state.settings.ai.timeout)) s",
                        value: aiBinding(\.timeout), in: 30...900, step: 30)
                Toggle("Stream explanations and document analysis",
                       isOn: aiBinding(\.streamingEnabled))
                Toggle("Request structured JSON output when supported",
                       isOn: aiBinding(\.useStructuredOutput))
                Text("Structured output is requested first, then a plain JSON response. Plans are always validated locally.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private var connectionLabel: some View {
        switch state.connectionState {
        case .connected(let models, let latency):
            Label(String(format: "%d models · %.0f ms", models, latency * 1000),
                  systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green).font(.caption)
        case .connecting:
            Label("Connecting…", systemImage: "arrow.triangle.2.circlepath")
                .font(.caption).foregroundStyle(.secondary)
        case .failed(let message):
            Label(message, systemImage: "xmark.octagon.fill")
                .foregroundStyle(.red).font(.caption).lineLimit(2)
        case .unknown:
            Label("Not checked", systemImage: "questionmark.circle").font(.caption)
        }
    }
}

// MARK: - PDF

private struct PDFSettingsTab: View {
    @EnvironmentObject private var state: AppState

    private func binding<T>(_ keyPath: WritableKeyPath<AppSettings, T>) -> Binding<T> {
        Binding(
            get: { state.settings[keyPath: keyPath] },
            set: {
                state.settingsStore.settings[keyPath: keyPath] = $0
                state.syncRuntimeSettings()
            }
        )
    }

    var body: some View {
        Form {
            Section("Python engine") {
                HStack {
                    TextField("Virtual environment folder", text: binding(\.pythonVirtualEnv))
                        .textFieldStyle(.roundedBorder)
                    Button("Choose…") { chooseVirtualEnv() }
                    Button("Auto") { binding(\.pythonVirtualEnv).wrappedValue = "" }
                }
                HStack {
                    TextField("Python executable override", text: binding(\.pythonExecutable))
                        .textFieldStyle(.roundedBorder)
                    Button("Choose…") { choosePython() }
                    Button("Auto") { binding(\.pythonExecutable).wrappedValue = "" }
                }
                Text("Effective: \(state.effectivePython)")
                    .font(.caption2).foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Text("Defaults to ~/Library/Application Support/AairaPDFStudio/python-env (with automatic fallback to legacy AIPDFEditor if present).")
                    .font(.caption2).foregroundStyle(.secondary)
            }

            Section("OCR") {
                Picker("Preferred engine", selection: binding(\.preferredOCREngine)) {
                    Text("Apple Vision (recommended)").tag("vision")
                    Text("Tesseract").tag("tesseract")
                }
                TextField("Languages (comma separated)", text: Binding(
                    get: { state.settings.ocrLanguages.joined(separator: ", ") },
                    set: { newValue in
                        let languages = newValue.split(separator: ",")
                            .map { $0.trimmingCharacters(in: .whitespaces) }
                            .filter { !$0.isEmpty }
                        binding(\.ocrLanguages).wrappedValue = languages.isEmpty ? ["en-US"] : languages
                    }
                ))
                .textFieldStyle(.roundedBorder)
                Stepper("OCR render DPI: \(state.settings.ocrDPI)",
                        value: binding(\.ocrDPI), in: 150...600, step: 50)
                Toggle("Preprocess scanned pages before OCR", isOn: binding(\.ocrPreprocess.enabled))
                if state.settings.ocrPreprocess.enabled {
                    HStack(spacing: 14) {
                        Toggle("Grayscale", isOn: binding(\.ocrPreprocess.grayscale))
                        Toggle("Contrast", isOn: binding(\.ocrPreprocess.contrast))
                        Toggle("Denoise", isOn: binding(\.ocrPreprocess.denoise))
                        Toggle("Deskew", isOn: binding(\.ocrPreprocess.deskew))
                    }
                    .font(.caption)
                }
            }

            Section("Rendering & output") {
                Stepper("Diff / render DPI: \(state.settings.renderDPI)",
                        value: binding(\.renderDPI), in: 72...300, step: 12)
                LabeledContent("JPEG quality for re-encoded images") {
                    HStack {
                        Slider(value: Binding(
                            get: { Double(state.settings.outputQuality) },
                            set: { state.settingsStore.settings.outputQuality = Int($0) }
                        ), in: 60...100, step: 1)
                        Text("\(state.settings.outputQuality)")
                            .font(.caption.monospacedDigit())
                    }
                }
                Picker("Compression", selection: binding(\.compressionLevel)) {
                    Text("Lossless (recommended)").tag("lossless")
                    Text("Balanced (JPEG re-encode)").tag("balanced")
                    Text("Screen (Ghostscript)").tag("screen")
                    Text("eBook (Ghostscript)").tag("ebook")
                    Text("Printer (Ghostscript)").tag("printer")
                    Text("Prepress (Ghostscript)").tag("prepress")
                }
                Stepper("Max concurrent tasks: \(state.settings.maxConcurrentTasks)",
                        value: binding(\.maxConcurrentTasks), in: 1...8)
            }
        }
        .formStyle(.grouped)
    }

    private func chooseVirtualEnv() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = PythonBridge.applicationSupportDirectory
        if panel.runModal() == .OK, let url = panel.url {
            binding(\.pythonVirtualEnv).wrappedValue = url.path
        }
    }

    private func choosePython() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.nameFieldStringValue = "python3"
        panel.directoryURL = URL(fileURLWithPath: "/opt/homebrew/bin")
        if panel.runModal() == .OK, let url = panel.url {
            binding(\.pythonExecutable).wrappedValue = url.path
        }
    }
}

// MARK: - Dependencies

private struct DependencySettingsTab: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if state.dependencies.isChecking {
                    ProgressView().controlSize(.small)
                }
                Text(state.dependencies.isReady
                     ? "All required dependencies are present"
                     : "\(state.dependencies.missingRequired.count) required item(s) need attention")
                    .font(.callout)
                    .foregroundStyle(state.dependencies.isReady ? .green : .orange)
                Spacer()
                Button("Refresh") {
                    Task {
                        await state.dependencies.refresh(
                            pythonPreference: state.settings.pythonExecutable.isEmpty
                                ? nil : state.settings.pythonExecutable,
                            virtualEnvPreference: state.settings.pythonVirtualEnv.isEmpty
                                ? nil : state.settings.pythonVirtualEnv
                        )
                    }
                }
            }
            .padding()
            if state.dependencies.usingLegacyVirtualEnv {
                InfoBanner(
                    text: "Using the existing legacy AIPDFEditor virtual environment. Run Scripts/install_dependencies.sh when convenient to create the new AairaPDFStudio environment.",
                    color: .blue,
                    icon: "info.circle"
                )
                .padding([.horizontal, .bottom], 10)
            }
            Divider()
            List {
                Section("Environment") {
                    ForEach(state.dependencies.dependencies.filter { $0.kind == "environment" }) { item in
                        row(item)
                    }
                }
                Section("Command-line tools") {
                    ForEach(state.dependencies.dependencies.filter { $0.kind == "tool" }) { item in
                        row(item)
                    }
                }
                Section("Python packages") {
                    ForEach(state.dependencies.dependencies.filter { $0.kind == "package" }) { item in
                        row(item)
                    }
                }
            }
            Divider()
            HStack {
                Button("Copy install command") {
                    let script = Bundle.main.resourceURL?
                        .appendingPathComponent("Scripts/install_dependencies.sh").path
                        ?? "Scripts/install_dependencies.sh"
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString("bash \"\(script)\"", forType: .string)
                }
                Button("Show Scripts folder") {
                    if let url = Bundle.main.resourceURL?.appendingPathComponent("Scripts") {
                        NSWorkspace.shared.open(url)
                    }
                }
                Spacer()
                if let last = state.dependencies.lastChecked {
                    Text("Checked \(last.formatted(date: .omitted, time: .shortened))")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            .padding(10)
        }
    }

    private func row(_ item: DependencyManager.Dependency) -> some View {
        let icon: String
        let tint: Color
        switch item.status {
        case .ready:
            icon = "checkmark.circle.fill"
            tint = .green
        case .outdated:
            icon = "exclamationmark.triangle.fill"
            tint = .orange
        default:
            icon = item.required ? "xmark.octagon.fill" : "exclamationmark.circle"
            tint = item.required ? .red : .orange
        }
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(item.name).font(.callout.weight(.medium))
                    if item.required { Badge(text: "required", color: .secondary) }
                    if item.status == .outdated { Badge(text: "outdated", color: .orange) }
                    if let version = item.version {
                        Text(version).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                if let path = item.path {
                    Text(path).font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(.secondary).lineLimit(1).textSelection(.enabled)
                }
                if item.status != .ready, let hint = item.hint {
                    Text(hint).font(.caption2).foregroundStyle(.orange)
                }
            }
            Spacer()
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Storage

private struct StorageSettingsTab: View {
    @EnvironmentObject private var state: AppState
    @Binding var cacheBytes: Int
    @Binding var workspacePath: String

    private func binding<T>(_ keyPath: WritableKeyPath<AppSettings, T>) -> Binding<T> {
        Binding(
            get: { state.settings[keyPath: keyPath] },
            set: {
                state.settingsStore.settings[keyPath: keyPath] = $0
                state.syncRuntimeSettings()
            }
        )
    }

    var body: some View {
        Form {
            Section("Workspace") {
                HStack {
                    TextField("Working directory", text: binding(\.workingDirectory),
                              prompt: Text(PythonBridge.applicationSupportDirectory.path))
                        .textFieldStyle(.roundedBorder)
                    Button("Choose…") { chooseWorkingDirectory() }
                    Button("Reset") {
                        binding(\.workingDirectory).wrappedValue = ""
                        Task { await refreshStats() }
                    }
                }
                HStack {
                    Text("Job & OCR cache: \(ByteCountFormatter.string(fromByteCount: Int64(cacheBytes), countStyle: .file))")
                        .font(.caption)
                    Spacer()
                    Button("Open in Finder") {
                        let url = URL(fileURLWithPath: workspacePath, isDirectory: true)
                        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(url)
                    }
                    Button("Clear cache") {
                        Task {
                            try? await WorkspaceManager.shared.removeAllJobs()
                            ThumbnailProvider.shared.removeAll()
                            cacheBytes = await WorkspaceManager.shared.diskUsage()
                            state.log(.info, "Storage", "Cleared job, inspection, OCR, and thumbnail caches")
                        }
                    }
                }
                Stepper("Temporary files retained for \(state.settings.tempRetentionDays) days",
                        value: binding(\.tempRetentionDays), in: 1...90)
            }

            Section("Privacy") {
                Toggle("Restrict AI networking to the local machine",
                       isOn: binding(\.localOnlyNetworking))
                Toggle("Record processing history", isOn: binding(\.recordHistory))
                Toggle("Include document text in logs", isOn: binding(\.storeDocumentTextInLogs))
                Text("Documents, page images and instructions stay on this Mac. Only the local oMLX endpoint is contacted.")
                    .font(.caption2).foregroundStyle(.secondary)
            }

            Section("Limits") {
                Stepper("Maximum PDF size: \(state.settings.maxPDFSizeMB) MB",
                        value: binding(\.maxPDFSizeMB), in: 10...2000, step: 10)
                Stepper("Maximum page count: \(state.settings.maxPageCount)",
                        value: binding(\.maxPageCount), in: 10...5000, step: 10)
                Stepper("Maximum raster image size: \(state.settings.maxImageMegapixels) MP",
                        value: binding(\.maxImageMegapixels), in: 10...500, step: 10)
                Stepper("Maximum decompressed memory cap: \(state.settings.maxDecompressedMB) MB",
                        value: binding(\.maxDecompressedMB), in: 64...4096, step: 64)
            }

            Section("Maintenance") {
                HStack {
                    Button("Clear processing history") {
                        state.clearAllHistory()
                    }
                    Button("Export diagnostics") { state.exportDiagnostics() }
                    Spacer()
                }
            }
        }
        .formStyle(.grouped)
        .onChange(of: state.settings.workingDirectory) { _, _ in
            Task { await refreshStats() }
        }
    }

    private func chooseWorkingDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            binding(\.workingDirectory).wrappedValue = url.path
            Task { await refreshStats() }
        }
    }

    private func refreshStats() async {
        await WorkspaceManager.shared.configure(workingDirectory: state.settings.workingDirectory)
        workspacePath = await WorkspaceManager.shared.rootDirectory.path
        cacheBytes = await WorkspaceManager.shared.diskUsage()
    }
}
