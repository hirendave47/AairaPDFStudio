import PDFKit
import SwiftUI

struct PDFWorkspaceView: View {
    @EnvironmentObject private var state: AppState
    @StateObject private var proxy = PDFViewProxy()
    @StateObject private var sync = PDFScrollSync()
    @State private var isDropTargeted = false
    @State private var showImporter = false

    var body: some View {
        VStack(spacing: 0) {
            if state.document == nil {
                EmptyWorkspaceView(isTargeted: $isDropTargeted) { showImporter = true }
                    .padding()
                    .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                        handleDrop(providers)
                    }
            } else {
                if state.comparisonMode, state.modifiedDocument != nil {
                    comparisonHeader
                    HSplitView {
                        panel(title: "Original", subtitle: originalSubtitle, document: state.document,
                              role: .primary, tint: .secondary)
                        panel(title: "Modified", subtitle: modifiedSubtitle,
                              document: state.modifiedDocument, role: .secondary, tint: .green)
                    }
                } else {
                    PDFKitView(document: state.document, currentPage: $state.currentPage,
                               proxy: proxy, role: .primary)
                        .overlay(alignment: .topTrailing) {
                            if state.executionResult != nil {
                                Badge(text: "Previewing modified output", color: .green)
                                    .padding(10)
                            }
                        }
                }
                Divider()
                viewerBar
            }
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.pdf],
                      allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first {
                state.importDocument(url: url)
            }
        }
        .onChange(of: state.currentPage) { _, newValue in
            proxy.goToPage(newValue)
        }
        .onChange(of: state.comparisonMode) { _, enabled in
            if enabled, let primary = proxy.primary, let secondary = proxy.secondary {
                sync.bind(primary, secondary)
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private var originalSubtitle: String {
        guard let info = state.documentInfo else { return "" }
        return "\(info.pageCount) pages · \(info.fileSizeLabel)"
    }

    private var modifiedSubtitle: String {
        guard let result = state.executionResult else { return "Not generated" }
        return "\(result.pageCount) pages · \(ByteCountFormatter.string(fromByteCount: Int64(result.outputSize), countStyle: .file))"
    }

    private func panel(title: String, subtitle: String, document: PDFDocument?,
                       role: PDFKitView.PDFViewProxyRole, tint: Color) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(title).font(.caption.weight(.semibold))
                StatusDot(color: tint)
                Text(subtitle).font(.caption2).foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color(nsColor: .controlBackgroundColor))
            PDFKitView(document: document, currentPage: $state.currentPage,
                       sync: sync, proxy: proxy, role: role)
        }
        .frame(minWidth: 260)
    }

    private var comparisonHeader: some View {
        HStack(spacing: 10) {
            Label("Side-by-side comparison", systemImage: "rectangle.split.2x1")
                .font(.caption.weight(.semibold))
            if let comparison = state.executionResult?.comparison {
                Text(comparison.summaryText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                state.comparisonMode = false
            } label: {
                Label("Show modified only", systemImage: "rectangle")
                    .font(.caption)
            }
            .buttonStyle(.link)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.accentColor.opacity(0.08))
    }

    private var viewerBar: some View {
        HStack(spacing: 12) {
            Button {
                state.currentPage = max(1, state.currentPage - 1)
            } label: { Image(systemName: "chevron.left") }
                .buttonStyle(.borderless)
                .disabled(state.currentPage <= 1)
                .help("Previous page")

            Text("Page \(state.currentPage) of \(state.document?.pageCount ?? 0)")
                .font(.caption.monospacedDigit())
                .frame(minWidth: 96)

            Button {
                state.currentPage = min(state.document?.pageCount ?? 1, state.currentPage + 1)
            } label: { Image(systemName: "chevron.right") }
                .buttonStyle(.borderless)
                .disabled(state.currentPage >= (state.document?.pageCount ?? 1))
                .help("Next page")

            Divider().frame(height: 14)

            Button { proxy.zoomOut() } label: { Image(systemName: "minus.magnifyingglass") }
                .buttonStyle(.borderless).help("Zoom out")
            Button { proxy.zoomIn() } label: { Image(systemName: "plus.magnifyingglass") }
                .buttonStyle(.borderless).help("Zoom in")
            Button("Fit Width") { proxy.fitWidth() }
                .buttonStyle(.borderless).font(.caption).help("Fit width")
            Button("Fit Page") { proxy.fitPage() }
                .buttonStyle(.borderless).font(.caption).help("Fit page")

            Spacer()

            if state.ocrProgress != nil || state.isRunningOCR {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("OCR \(state.ocrProgress?.done ?? 0)/\(state.ocrProgress?.total ?? 0)")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            if let ocr = state.ocrResults[state.currentPage] {
                Badge(text: "OCR \(Int(ocr.averageConfidence * 100))%", color: .blue)
            }
            Toggle(isOn: Binding(
                get: { state.comparisonMode },
                set: { state.comparisonMode = $0 && state.modifiedDocument != nil }
            )) {
                Label("Compare", systemImage: "rectangle.split.2x1").font(.caption)
            }
            .toggleStyle(.button)
            .disabled(state.modifiedDocument == nil)
            .help("Show the original and corrected output side by side")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first else { return false }
        _ = provider.loadObject(ofClass: URL.self) { url, _ in
            guard let url else { return }
            Task { @MainActor in
                state.importDocument(url: url)
            }
        }
        return true
    }
}
