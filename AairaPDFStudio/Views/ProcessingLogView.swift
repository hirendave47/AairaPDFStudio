import SwiftUI

struct ProcessingLogView: View {
    @EnvironmentObject private var state: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var filter: LogLevel?
    @State private var search = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("Processing log").font(.headline)
                Spacer()
                Picker("", selection: $filter) {
                    Text("All").tag(LogLevel?.none)
                    Text("Info").tag(LogLevel?.some(.info))
                    Text("Success").tag(LogLevel?.some(.success))
                    Text("Warnings").tag(LogLevel?.some(.warning))
                    Text("Errors").tag(LogLevel?.some(.error))
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 330)
                .accessibilityLabel("Filter log level")
                Button {
                    state.exportDiagnostics()
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
                .accessibilityLabel("Export sanitised diagnostics")
                Button("Clear") { state.clearLogs() }
                    .accessibilityLabel("Clear processing logs")
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding()
            Divider()
            ScrollViewReader { proxy in
                List(filtered) { entry in
                    HStack(alignment: .top, spacing: 8) {
                        Text(entry.formattedTime)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Image(systemName: entry.level.symbol)
                            .foregroundStyle(entry.level.color)
                            .font(.caption2)
                        Text(entry.category)
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(width: 62, alignment: .leading)
                        Text(entry.message)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                        Spacer()
                    }
                    .id(entry.id)
                }
                .onChange(of: state.logs.count) { _, _ in
                    if let last = filtered.last {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
        }
        .frame(width: 780, height: 520)
        .searchable(text: $search, prompt: "Filter log messages")
    }

    private var filtered: [ProcessingLogEntry] {
        state.logs.filter { entry in
            (filter == nil || entry.level == filter)
                && (search.isEmpty || entry.message.localizedCaseInsensitiveContains(search)
                    || entry.category.localizedCaseInsensitiveContains(search))
        }
    }
}
