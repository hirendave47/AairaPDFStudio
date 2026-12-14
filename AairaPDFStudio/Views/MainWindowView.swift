import SwiftUI

struct MainWindowView: View {
    @EnvironmentObject private var state: AppState
    @State private var showImporter = false
    @State private var showInfo = false

    var body: some View {
        NavigationSplitView {
            DocumentSidebar()
                .navigationSplitViewColumnWidth(min: 230, ideal: 260, max: 330)
        } content: {
            PDFWorkspaceView()
                .navigationSplitViewColumnWidth(min: 420, ideal: 700)
        } detail: {
            AIEditorPanel()
                .navigationSplitViewColumnWidth(min: 330, ideal: 400, max: 520)
        }
        .navigationTitle(state.documentURL?.lastPathComponent ?? "Aaira PDF Studio")
        .navigationSubtitle(subtitle)
        .toolbar { toolbarContent }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.pdf], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result, let first = urls.first {
                for url in urls {
                    let std = url.standardizedFileURL
                    if !state.openDocuments.contains(std) { state.openDocuments.append(std) }
                }
                state.importDocument(url: first)
            }
        }
        .sheet(isPresented: $showInfo) {
            DocumentInfoView().environmentObject(state)
        }
        .sheet(isPresented: $state.showLogs) {
            ProcessingLogView().environmentObject(state)
        }
        .alert("Aaira PDF Studio", isPresented: $state.showError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(state.errorMessage ?? "Unknown error")
        }
        .overlay(alignment: .bottom) {
            if let toast = state.toastMessage {
                Text(toast)
                    .font(.caption)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(.regularMaterial, in: Capsule())
                    .shadow(radius: 6)
                    .padding(.bottom, 18)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .task(id: toast) {
                        try? await Task.sleep(nanoseconds: 2_400_000_000)
                        withAnimation { state.toastMessage = nil }
                    }
            }
        }
        .task {
            await state.bootstrap()
        }
        .frame(minWidth: 1080, minHeight: 680)
    }

    private var subtitle: String {
        guard let info = state.documentInfo else { return "Local • Private • Deterministic" }
        return "\(info.pageCount) pages · \(info.classificationLabel) · \(info.fileSizeLabel)"
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button {
                showImporter = true
            } label: {
                Label("Open", systemImage: "folder")
            }
            .help("Open PDFs (⌘O)")
            .keyboardShortcut("o", modifiers: .command)

            Button {
                state.mergeWithFiles()
            } label: {
                Label("Merge PDFs…", systemImage: "doc.on.doc")
            }
            .disabled(state.documentURL == nil || state.isBusy)
            .help("Append other PDFs to the active document")

            Button {
                state.exportOutput()
            } label: {
                Label("Save As", systemImage: "square.and.arrow.down")
            }
            .disabled(!state.canExport)
            .help(state.validationReport?.failed == true
                  ? "Export disabled because validation failed"
                  : "Save the corrected PDF (⌘S)")
            .keyboardShortcut("s", modifiers: .command)

            Button {
                state.exportReport()
            } label: {
                Label("Export Report", systemImage: "doc.text")
            }
            .disabled(state.executionResult == nil)
            .help("Export the validation report")
        }

        ToolbarItemGroup(placement: .automatic) {
            Button {
                state.startUndo()
            } label: {
                Label("Undo", systemImage: "arrow.uturn.backward")
            }
            .disabled(!state.canUndo)
            .help("Undo the last applied plan (⌘Z)")
            .keyboardShortcut("z", modifiers: .command)

            Button {
                state.startRedo()
            } label: {
                Label("Redo", systemImage: "arrow.uturn.forward")
            }
            .disabled(!state.canRedo)
            .help("Redo (⇧⌘Z)")
            .keyboardShortcut("z", modifiers: [.command, .shift])

            Button {
                state.comparisonMode.toggle()
            } label: {
                Label("Compare", systemImage: "rectangle.split.2x1")
            }
            .disabled(state.modifiedDocument == nil)
            .help("Compare original and modified output (⌘D)")
            .keyboardShortcut("d", modifiers: .command)
        }

        ToolbarItemGroup(placement: .primaryAction) {
            if state.isBusy || state.isExplaining {
                Button {
                    state.cancelCurrentWork()
                } label: {
                    Label("Cancel", systemImage: "stop.circle")
                }
                .help("Cancel the running task")
            }
            Button {
                showInfo = true
            } label: {
                Label("Document info", systemImage: "info.circle")
            }
            .disabled(state.documentInfo == nil)
            .help("Show document information")

            Button {
                state.showLogs = true
            } label: {
                Label("Log", systemImage: "list.bullet.rectangle")
            }
            .help("Open the processing log")

            SettingsLink {
                Label("Settings", systemImage: "gearshape")
            }
            .help("Open settings (⌘,)")
        }
    }
}
