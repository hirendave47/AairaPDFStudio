import SwiftUI

struct DocumentInfoView: View {
    @EnvironmentObject private var state: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Document information").font(.headline)
                Spacer()
                if state.documentURL != nil {
                    Button {
                        state.startReinspect()
                    } label: {
                        Label("Re-inspect", systemImage: "arrow.clockwise")
                    }
                    .disabled(state.isBusy)
                }
                Button("Done") { dismiss() }
            }
            .padding()
            Divider()
            if let info = state.documentInfo {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        section("Summary") {
                            KeyValueRow(key: "File", value: URL(fileURLWithPath: info.path).lastPathComponent)
                            if let version = info.pdfVersion, !version.isEmpty {
                                KeyValueRow(key: "PDF version", value: version)
                            }
                            KeyValueRow(key: "Size", value: info.fileSizeLabel)
                            KeyValueRow(key: "Pages", value: "\(info.pageCount)")
                            KeyValueRow(key: "Type", value: info.classificationLabel)
                            KeyValueRow(key: "Text layer", value: info.hasTextLayer ? "Present" : "Missing (OCR needed)")
                            KeyValueRow(key: "Encrypted", value: info.encrypted ? "Yes" : "No")
                            KeyValueRow(key: "Signatures", value: info.signatures.summary)
                            KeyValueRow(key: "SHA-256", value: info.sha256)
                        }
                        if let secondary = info.secondaryVerification {
                            section("Secondary verification") {
                                if let pages = secondary.pdfinfoPages {
                                    KeyValueRow(key: "pdfinfo pages", value: "\(pages)")
                                }
                                if let version = secondary.pdfinfoVersion, !version.isEmpty {
                                    KeyValueRow(key: "pdfinfo ver", value: version)
                                }
                                if let status = secondary.qpdfStatus, !status.isEmpty {
                                    KeyValueRow(key: "qpdf --check", value: status)
                                }
                                if let detail = secondary.qpdfDetail, !detail.isEmpty {
                                    Text(detail)
                                        .font(.system(size: 9, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                }
                                if let fontsCount = secondary.pdffontsCount {
                                    KeyValueRow(key: "pdffonts", value: "\(fontsCount) font entry(s)")
                                }
                                if let warning = secondary.pdfinfoWarning, !warning.isEmpty {
                                    InfoBanner(text: warning)
                                }
                            }
                        }
                        section("Metadata") {
                            if info.metadata.isEmpty {
                                Text("No embedded metadata").font(.caption).foregroundStyle(.secondary)
                            }
                            ForEach(info.metadata.keys.sorted(), id: \.self) { key in
                                KeyValueRow(key: key.capitalized, value: info.metadata[key] ?? "")
                            }
                        }
                        section("Pages") {
                            ForEach(info.pages) { page in
                                HStack(spacing: 8) {
                                    Text("\(page.number)")
                                        .font(.system(size: 10, design: .monospaced))
                                        .frame(width: 24, alignment: .trailing)
                                    Text(page.classificationLabel)
                                        .font(.caption)
                                        .frame(width: 62, alignment: .leading)
                                    Text(page.orientationLabel)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .frame(width: 64, alignment: .leading)
                                    Text(page.sizeLabel)
                                        .font(.caption2).foregroundStyle(.secondary)
                                    if page.rotation != 0 {
                                        Text("↻ \(page.rotation)°").font(.caption2).foregroundStyle(.orange)
                                    }
                                    Spacer()
                                    if page.error != nil {
                                        Badge(text: "damaged", color: .red)
                                    }
                                    if page.imageCount > 0 {
                                        Text("\(page.imageCount) img").font(.caption2).foregroundStyle(.secondary)
                                    }
                                    if let dpi = page.estimatedImageDpi {
                                        Text("\(Int(dpi)) dpi").font(.caption2).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        section("Fonts") {
                            if info.fonts.isEmpty {
                                Text("No embedded fonts (scanned document)").font(.caption).foregroundStyle(.secondary)
                            }
                            ForEach(info.fonts.prefix(20)) { font in
                                HStack {
                                    Text(font.baseFont).font(.caption)
                                    Spacer()
                                    Text(font.type).font(.caption2).foregroundStyle(.secondary)
                                    Badge(text: font.embedded ? "embedded" : "external",
                                          color: font.embedded ? .green : .orange)
                                }
                            }
                        }
                        if !info.formFields.isEmpty {
                            section("Form fields") {
                                ForEach(info.formFields) { field in
                                    HStack {
                                        Text(field.name ?? "unnamed").font(.caption)
                                        if !field.displayValue.isEmpty {
                                            Text("= \(field.displayValue)")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                        Spacer()
                                        Text(field.type ?? "").font(.caption2).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        section("Security") {
                            KeyValueRow(key: "Encryption", value: info.permissions.encrypted ? "Enabled" : "None")
                            KeyValueRow(key: "Printing", value: (info.permissions.canPrint ?? true) ? "Allowed" : "Restricted")
                            KeyValueRow(key: "Copying", value: (info.permissions.canCopy ?? true) ? "Allowed" : "Restricted")
                            KeyValueRow(key: "Modification", value: (info.permissions.canModify ?? true) ? "Allowed" : "Restricted")
                            KeyValueRow(key: "Cryptographic sigs", value: info.signatures.signed ? "Present (verified/embedded)" : (info.signatures.hasSignatureFields ? "Signature field(s) present" : "None"))
                            if let marks = info.signatures.visualMarks, !marks.isEmpty {
                                KeyValueRow(key: "Visual auth marks", value: "\(marks.count) stamp/signature region(s) (non-cryptographic)")
                            }
                            if let linearized = info.permissions.linearized {
                                KeyValueRow(key: "Linearized", value: linearized ? "Yes" : "No")
                            }
                            if let detail = info.signatures.detail, !detail.isEmpty {
                                Text(detail).font(.system(size: 9, design: .monospaced))
                                    .foregroundStyle(.secondary).textSelection(.enabled)
                            }
                        }
                    }
                    .padding(20)
                }
            } else {
                Text("Import a document to inspect it.").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: 660, height: 580)
    }

    private func section<T: View>(_ title: String, @ViewBuilder content: () -> T) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            SectionHeader(title)
            content()
        }
    }
}
