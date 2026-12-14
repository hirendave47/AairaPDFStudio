import AppKit
import PDFKit
import SwiftUI

struct PDFWorkspaceView: View {
    @EnvironmentObject private var state: AppState
    @StateObject private var proxy = PDFViewProxy()
    @StateObject private var sync = PDFScrollSync()
    @State private var isDropTargeted = false
    @State private var showImporter = false

    private var activePageCount: Int {
        switch state.viewerMode {
        case .modified:
            return state.modifiedDocument?.pageCount ?? state.document?.pageCount ?? 0
        default:
            return state.document?.pageCount ?? 0
        }
    }

    private var visibleHighlights: [PDFTargetHighlight] {
        state.showPlanHighlights ? state.planHighlights : []
    }

    var body: some View {
        VStack(spacing: 0) {
            if state.document == nil {
                EmptyWorkspaceView(isTargeted: $isDropTargeted) { showImporter = true }
                    .padding()
            } else {
                if state.modifiedDocument != nil {
                    modeBanner
                }
                viewerContent
                Divider()
                viewerBar
            }
        }
        .overlay {
            if isDropTargeted && state.document != nil {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8]))
                    .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                    .overlay {
                        Label("Drop PDF to open", systemImage: "arrow.down.doc.fill")
                            .font(.headline)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(.regularMaterial, in: Capsule())
                    }
                    .padding(16)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers)
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.pdf],
                      allowsMultipleSelection: true) { result in
            if case .success(let urls) = result, let first = urls.first {
                for url in urls {
                    let std = url.standardizedFileURL
                    if !state.openDocuments.contains(std) { state.openDocuments.append(std) }
                }
                state.importDocument(url: first)
            }
        }
        .onChange(of: state.currentPage) { _, newValue in
            proxy.goToPage(newValue)
        }
        .onChange(of: state.focusRequest) { _, request in
            guard let request else { return }
            if state.viewerMode == .diff {
                state.viewerMode = .original
            }
            proxy.jump(toPage: request.page, rect: request.rect, isTopLeftSpace: request.isTopLeftSpace)
        }
        .onChange(of: state.viewerMode) { _, mode in
            if mode == .compare, let primary = proxy.primary, let secondary = proxy.secondary {
                sync.bind(primary, secondary)
            } else {
                sync.unbind()
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    @ViewBuilder
    private var viewerContent: some View {
        switch state.viewerMode {
        case .original:
            PDFKitView(document: state.document,
                       currentPage: $state.currentPage,
                       proxy: proxy,
                       role: .primary,
                       highlights: visibleHighlights,
                       selectedOperationID: state.selectedOperationID)
        case .modified:
            PDFKitView(document: state.modifiedDocument ?? state.document,
                       currentPage: $state.currentPage,
                       proxy: proxy, role: .primary)
                .overlay(alignment: .topTrailing) {
                    if state.modifiedDocument != nil {
                        Badge(text: state.validationReport?.failed == true
                              ? "Modified output (validation failed)"
                              : "Modified output",
                              color: state.validationReport?.failed == true ? .red : .green)
                            .padding(10)
                    }
                }
        case .compare:
            HSplitView {
                panel(title: "Original", subtitle: originalSubtitle, document: state.document,
                      role: .primary, tint: .secondary,
                      highlights: visibleHighlights,
                      selectedOperationID: state.selectedOperationID)
                panel(title: "Modified", subtitle: modifiedSubtitle,
                      document: state.modifiedDocument, role: .secondary,
                      tint: state.validationReport?.failed == true ? .red : .green)
            }
        case .diff:
            diffOverlayView
        }
    }

    @ViewBuilder
    private var diffOverlayView: some View {
        let pageDiff = state.executionResult?.comparison?.pageInfo(for: state.currentPage)
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("Visual diff · Page \(state.currentPage)")
                    .font(.caption.weight(.semibold))
                if let pct = pageDiff?.differencePercent {
                    Badge(text: String(format: "%.2f%% pixels changed", pct),
                          color: pct > 0 ? .orange : .green)
                }
                if let regions = pageDiff?.regions, !regions.isEmpty {
                    Badge(text: "\(regions.count) region(s)", color: .red)
                }
                if let ssim = pageDiff?.ssim {
                    Badge(text: String(format: "SSIM %.4f", ssim), color: .blue)
                }
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color(nsColor: .controlBackgroundColor))

            if let path = pageDiff?.diffPreview,
               let image = NSImage(contentsOfFile: path) {
                ScrollView([.horizontal, .vertical]) {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .padding(16)
                        .frame(maxWidth: .infinity)
                        .accessibilityLabel("Visual difference overlay for page \(state.currentPage)")
                }
            } else if let reason = pageDiff?.changeReason, !reason.isEmpty {
                ContentUnavailableView(
                    "Diff image unavailable",
                    systemImage: "square.on.square.dashed",
                    description: Text("Page \(state.currentPage): \(reason.replacingOccurrences(of: "_", with: " ")).")
                )
            } else {
                ContentUnavailableView(
                    "No visual difference on page \(state.currentPage)",
                    systemImage: "checkmark.circle",
                    description: Text("Crimson highlight overlays are generated for pages whose rendered pixels changed.")
                )
            }
        }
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
                       role: PDFKitView.PDFViewProxyRole, tint: Color,
                       highlights: [PDFTargetHighlight] = [],
                       selectedOperationID: String? = nil) -> some View {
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
                       sync: sync, proxy: proxy, role: role,
                       highlights: highlights,
                       selectedOperationID: selectedOperationID)
        }
        .frame(minWidth: 260)
    }

    private var modeBanner: some View {
        HStack(spacing: 10) {
            Picker("Viewer mode", selection: $state.viewerMode) {
                ForEach(ViewerMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 310)
            .accessibilityLabel("Document view mode")

            if let comparison = state.executionResult?.comparison {
                Text(comparison.summaryText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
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
                .accessibilityLabel("Previous page")

            Text("Page \(state.currentPage) of \(activePageCount)")
                .font(.caption.monospacedDigit())
                .frame(minWidth: 96)

            Button {
                state.currentPage = min(max(1, activePageCount), state.currentPage + 1)
            } label: { Image(systemName: "chevron.right") }
                .buttonStyle(.borderless)
                .disabled(state.currentPage >= max(1, activePageCount))
                .help("Next page")
                .accessibilityLabel("Next page")

            Divider().frame(height: 14)

            Button { proxy.zoomOut() } label: { Image(systemName: "minus.magnifyingglass") }
                .buttonStyle(.borderless)
                .disabled(state.viewerMode == .diff)
                .help("Zoom out")
                .accessibilityLabel("Zoom out")
            Button { proxy.zoomIn() } label: { Image(systemName: "plus.magnifyingglass") }
                .buttonStyle(.borderless)
                .disabled(state.viewerMode == .diff)
                .help("Zoom in")
                .accessibilityLabel("Zoom in")
            Button("Fit Width") { proxy.fitWidth() }
                .buttonStyle(.borderless)
                .font(.caption)
                .disabled(state.viewerMode == .diff)
                .help("Fit page width")
                .accessibilityLabel("Fit page width")
            Button("Fit Page") { proxy.fitPage() }
                .buttonStyle(.borderless)
                .font(.caption)
                .disabled(state.viewerMode == .diff)
                .help("Fit whole page")
                .accessibilityLabel("Fit whole page")

            Spacer()

            if state.ocrProgress != nil || state.isRunningOCR {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("OCR \(state.ocrProgress?.done ?? 0)/\(state.ocrProgress?.total ?? 0)")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            if let ocr = state.ocrResults[state.currentPage] {
                Badge(text: "\(ocr.engineDisplayName) \(Int(ocr.averageConfidence * 100))%",
                      color: ocr.isLowConfidence ? .orange : .blue)
            }
            if !state.planHighlights.isEmpty {
                Toggle(isOn: $state.showPlanHighlights) {
                    Label("\(state.planHighlights.count)", systemImage: "viewfinder")
                        .font(.caption)
                }
                .toggleStyle(.button)
                .disabled(state.viewerMode == .modified || state.viewerMode == .diff)
                .help("Highlight targeted plan regions on the original PDF")
                .accessibilityLabel("Toggle proposed operation target highlights")
            }
            Toggle(isOn: Binding(
                get: { state.viewerMode == .compare },
                set: { state.comparisonMode = $0 && state.modifiedDocument != nil }
            )) {
                Label("Compare", systemImage: "rectangle.split.2x1").font(.caption)
            }
            .toggleStyle(.button)
            .disabled(state.modifiedDocument == nil)
            .help("Show the original and corrected output side by side")
            .accessibilityLabel("Toggle side-by-side comparison")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        let matching = providers.filter { $0.canLoadObject(ofClass: URL.self) }
        guard !matching.isEmpty else { return false }
        for (index, provider) in matching.enumerated() {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url, url.pathExtension.lowercased() == "pdf" else { return }
                Task { @MainActor in
                    let std = url.standardizedFileURL
                    if !state.openDocuments.contains(std) {
                        state.openDocuments.append(std)
                    }
                    if index == 0 {
                        state.importDocument(url: std)
                    }
                }
            }
        }
        return true
    }
}
