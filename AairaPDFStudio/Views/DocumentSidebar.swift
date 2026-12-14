import SwiftUI

struct DocumentSidebar: View {
    @EnvironmentObject private var state: AppState
    @State private var showMetadata = false
    @State private var showImporter = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                if state.isInspecting {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Inspecting document…").font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let info = state.documentInfo {
                    documentCard(info)
                    if !state.inspectionWarnings.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(state.inspectionWarnings, id: \.self) { warning in
                                InfoBanner(text: warning)
                            }
                        }
                    }
                    pagesSection(info)
                    if showMetadata { metadataSection(info) }
                } else {
                    tips
                }
                recentSection
                dependencySection
            }
            .padding(14)
        }
        .background(.thinMaterial)
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.pdf]) { result in
            if case .success(let url) = result {
                state.importDocument(url: url)
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "doc.badge.gearshape")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Aaira PDF Studio").font(.headline)
                    Text("Local document intelligence").font(.system(size: 9))
                        .foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 6) {
                Button {
                    showImporter = true
                } label: {
                    Label("Open", systemImage: "folder.badge.plus")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.regular)
                .disabled(state.isInspecting)

                Button {
                    showMetadata.toggle()
                } label: {
                    Image(systemName: "info.circle")
                }
                .disabled(state.documentInfo == nil)
                .help("Document metadata")
            }
        }
    }

    private func documentCard(_ info: PDFDocumentInfo) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(URL(fileURLWithPath: info.path).lastPathComponent)
                .font(.subheadline.weight(.semibold))
                .lineLimit(2)
            HStack(spacing: 5) {
                Badge(text: info.classificationLabel,
                      color: info.documentClassification == "scanned" ? .orange : .blue)
                Badge(text: "\(info.pageCount) pages", color: .secondary)
                if info.signatures.hasSignatureFields {
                    Badge(text: "Signed", color: .purple)
                }
                if info.encrypted {
                    Badge(text: "Encrypted", color: .red)
                }
            }
            KeyValueRow(key: "Size", value: info.fileSizeLabel)
            KeyValueRow(key: "SHA-256", value: String(info.sha256.prefix(18)) + "…")
            if !info.hasTextLayer {
                Text("No embedded text layer · OCR required")
                    .font(.caption2).foregroundStyle(.orange)
            }
            if let first = info.pages.first {
                KeyValueRow(key: "Page size",
                            value: String(format: "%.0f × %.0f pt%@", first.width, first.height,
                                          info.pageSizeMixed ? " (mixed)" : ""))
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
    }

    private func pagesSection(_ info: PDFDocumentInfo) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader("Pages", systemImage: "square.grid.2x2") {
                HStack(spacing: 4) {
                    if state.documentInfo?.needsOCR == true {
                        Button {
                            Task { await state.runOCR() }
                        } label: {
                            Image(systemName: "text.viewfinder")
                        }
                        .buttonStyle(.borderless)
                        .help("Run OCR on scanned pages")
                        .disabled(state.isRunningOCR)
                    }
                    Text("\(info.pageCount)").font(.caption2).foregroundStyle(.secondary)
                }
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 64), spacing: 8)], spacing: 8) {
                if let document = state.document {
                    ForEach(info.pages) { page in
                        Button {
                            state.currentPage = page.number
                        } label: {
                            PageThumbnail(document: document, pageNumber: page.number,
                                          width: 62,
                                          isSelected: state.currentPage == page.number)
                        }
                        .buttonStyle(.plain)
                        .help("Page \(page.number) · \(page.classificationLabel)")
                    }
                }
            }
        }
    }

    private func metadataSection(_ info: PDFDocumentInfo) -> some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 5) {
                ForEach(info.metadata.keys.sorted(), id: \.self) { key in
                    if let value = info.metadata[key], !value.isEmpty {
                        KeyValueRow(key: key.capitalized, value: value)
                    }
                }
                if !info.fonts.isEmpty {
                    Divider()
                    KeyValueRow(key: "Fonts", value: "\(info.fonts.count) embedded/subset fonts")
                }
                if !info.formFields.isEmpty {
                    KeyValueRow(key: "Form fields", value: "\(info.formFields.count)")
                }
                if !info.permissions.encrypted {
                    KeyValueRow(key: "Security", value: "No encryption")
                }
                KeyValueRow(key: "Signatures", value: info.signatures.summary)
                KeyValueRow(key: "Pages OCR'd", value: "\(state.ocrResults.count)")
            }
            .padding(.top, 6)
        } label: {
            SectionHeader("Document metadata", systemImage: "list.bullet.rectangle")
        }
    }

    private var tips: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader("How it works", systemImage: "sparkles")
            tipRow("1", "Import a PDF — inspected locally, page by page.")
            tipRow("2", "Describe the change in plain language.")
            tipRow("3", "Review the structured plan the local model proposes.")
            tipRow("4", "Apply — deterministic tools edit the PDF and verify it.")
            InfoBanner(text: "Original files are never overwritten. Every run gets a private workspace.",
                       color: .blue, icon: "lock.shield")
        }
    }

    private func tipRow(_ number: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(number)
                .font(.system(size: 9, weight: .bold))
                .frame(width: 16, height: 16)
                .background(Color.accentColor.opacity(0.15), in: Circle())
                .foregroundStyle(Color.accentColor)
            Text(text).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    private var recentSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionHeader("Recent", systemImage: "clock")
            if state.recentDocuments.isEmpty {
                Text("No recent documents").font(.caption2).foregroundStyle(.tertiary)
            } else {
                ForEach(state.recentDocuments.prefix(5)) { item in
                    Button {
                        state.importDocument(url: URL(fileURLWithPath: item.path))
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "doc").font(.caption)
                            VStack(alignment: .leading, spacing: 0) {
                                Text(URL(fileURLWithPath: item.path).lastPathComponent)
                                    .font(.caption).lineLimit(1)
                                Text("\(item.pageCount) pages")
                                    .font(.system(size: 9)).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var dependencySection: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionHeader("Local engine", systemImage: "cpu") {
                Text("\(state.dependencies.dependencies.filter { $0.status == .ready }.count) ready")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            switch state.connectionState {
            case .connected(let models, _):
                HStack(spacing: 5) {
                    StatusDot(color: .green)
                    Text("oMLX · \(models) models").font(.caption2)
                    Spacer()
                    if let selected = state.aiModels.first(where: { $0.id == state.selectedModel }) {
                        Text(selected.contextLabel).font(.system(size: 9)).foregroundStyle(.secondary)
                    }
                }
            case .connecting:
                HStack(spacing: 5) { ProgressView().controlSize(.mini); Text("Connecting to oMLX…").font(.caption2) }
            case .failed(let message):
                InfoBanner(text: "oMLX: \(message)", color: .red, icon: "bolt.horizontal.circle")
            case .unknown:
                Text("oMLX not checked yet").font(.caption2).foregroundStyle(.secondary)
            }
            if !state.dependencies.missingRequired.isEmpty {
                InfoBanner(text: "\(state.dependencies.missingRequired.count) required dependency item(s) missing. Open Settings → Dependencies.",
                           color: .orange)
            }
        }
    }
}
