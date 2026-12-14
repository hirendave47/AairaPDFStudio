import SwiftUI

struct AIEditorPanel: View {
    @EnvironmentObject private var state: AppState
    @State private var showDetails = false
    @State private var showHistory = false
    @State private var showAdvancedModel = false

    private let examples = [
        "Remove the text “UNSIGNED CORRECTED DRAFT”",
        "Add page numbers at the bottom centre",
        "Add a DRAFT watermark at 10% opacity",
        "Add the footer “Confidential · TLG Gaming India LLP”"
    ]

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    modelSection
                    instructionSection
                    actionSection
                    if state.progressMessage != nil || state.isPlanning || state.isExecuting || state.isRunningOCR {
                        progressSection
                    }
                    if let plan = state.plan {
                        planSection(plan)
                    }
                    if let result = state.executionResult {
                        resultSection(result)
                    }
                    if !state.explainText.isEmpty || state.isExplaining {
                        explanationSection
                    }
                    if !state.aiTurns.isEmpty {
                        historySection
                    }
                }
                .padding(14)
            }
            Divider()
            logFooter
        }
        .background(.thinMaterial)
        .sheet(isPresented: $showDetails) {
            if let plan = state.plan {
                OperationReviewView(plan: plan, issues: state.planIssues,
                                    validation: state.validationReport,
                                    rawResponse: state.planSource)
                    .environmentObject(state)
            }
        }
        .sheet(isPresented: $showHistory) {
            AIResponseHistoryView()
                .environmentObject(state)
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "wand.and.stars")
                .foregroundStyle(Color.accentColor)
            Text("AI Assistant").font(.headline)
            Spacer()
            connectionBadge
            Button {
                Task { await state.refreshModels() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .help("Refresh models from oMLX")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var connectionBadge: some View {
        switch state.connectionState {
        case .connected(let models, _):
            HStack(spacing: 4) {
                StatusDot(color: .green)
                Text("\(models) models").font(.caption2).foregroundStyle(.secondary)
            }
        case .connecting:
            HStack(spacing: 4) { ProgressView().controlSize(.mini); Text("Connecting").font(.caption2) }
        case .failed:
            HStack(spacing: 4) {
                StatusDot(color: .red)
                Text("Offline").font(.caption2).foregroundStyle(.red)
            }
        case .unknown:
            StatusDot(color: .gray)
        }
    }

    // MARK: - Models

    private var modelSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionHeader("Models", systemImage: "brain") {
                Button(showAdvancedModel ? "Hide vision" : "Vision model") {
                    withAnimation { showAdvancedModel.toggle() }
                }
                .buttonStyle(.link)
                .font(.caption2)
            }

            Menu {
                if state.aiModels.isEmpty {
                    Text("No models discovered — check Settings → AI")
                }
                ForEach(state.aiModels) { model in
                    Button {
                        state.updateAIConfig { $0.reasoningModel = model.id }
                    } label: {
                        if model.id == state.selectedModel {
                            Label(model.id, systemImage: "checkmark")
                        } else {
                            Text(model.id)
                        }
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "cpu")
                    Text(state.selectedModel.isEmpty ? "Select a model" : state.selectedModel)
                        .lineLimit(1)
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down").font(.caption2)
                }
                .font(.caption)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            }
            .menuStyle(.borderlessButton)

            if showAdvancedModel {
                Menu {
                    Text("Vision is used only for complex layouts")
                    ForEach(state.aiModels.filter(\.isVisionCapable)) { model in
                        Button(model.id) {
                            state.updateAIConfig { $0.visionModel = model.id }
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "eye")
                        Text(state.settings.ai.visionModel.isEmpty
                             ? "No vision model selected"
                             : state.settings.ai.visionModel)
                            .lineLimit(1)
                        Spacer()
                        Image(systemName: "chevron.up.chevron.down").font(.caption2)
                    }
                    .font(.caption)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                }
                .menuStyle(.borderlessButton)
            }
        }
    }

    // MARK: - Instruction

    private var instructionSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionHeader("Instruction", systemImage: "text.cursor")
            ZStack(alignment: .topLeading) {
                TextEditor(text: $state.instruction)
                    .font(.system(size: 12))
                    .frame(minHeight: 96, maxHeight: 150)
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(Color.secondary.opacity(0.25)))
                    .accessibilityLabel("Modification instruction")
                if state.instruction.isEmpty {
                    Text("Describe the change in plain language…")
                        .font(.system(size: 12))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 12)
                        .allowsHitTesting(false)
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(examples, id: \.self) { example in
                        Button {
                            state.instruction = example
                        } label: {
                            Text(example)
                                .font(.system(size: 10))
                                .lineLimit(1)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Color.accentColor.opacity(0.1), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    // MARK: - Actions

    private var actionSection: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    Task { await state.generatePlan() }
                } label: {
                    Label("Generate Plan", systemImage: "sparkles")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canGenerate)
                .keyboardShortcut(.return, modifiers: [.command])
                .help("Ask the local model to propose a validated modification plan (⌘↩)")

                Button {
                    Task { await state.applyPlan() }
                } label: {
                    Label("Apply", systemImage: "checkmark.seal")
                }
                .buttonStyle(.bordered)
                .tint(.green)
                .disabled(!canApply)
                .keyboardShortcut(.return, modifiers: [.command, .shift])
                .help("Execute the approved operations and verify the output (⇧⌘↩)")
            }
            HStack(spacing: 8) {
                Button {
                    Task { await state.runOCR() }
                } label: {
                    Label("OCR", systemImage: "text.viewfinder")
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .disabled(state.documentInfo == nil || state.isRunningOCR)
                .help("Recognise text on scanned pages with Apple Vision")

                Button {
                    Task { await state.explainPlan() }
                } label: {
                    Label("Explain", systemImage: "text.bubble")
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .disabled(state.plan == nil || state.isExplaining)

                Spacer()

                if state.isPlanning || state.isExecuting || state.isRunningOCR {
                    Button(role: .destructive) {
                        state.cancelCurrentWork()
                    } label: {
                        Label("Cancel", systemImage: "stop.circle")
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                } else {
                    Label(countLabel, systemImage: "checklist")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var countLabel: String {
        let total = state.plan?.operations.count ?? 0
        let enabled = state.enabledOperationIDs.count
        if total == 0 { return "No plan yet" }
        return "\(enabled)/\(total) operations selected"
    }

    private var canGenerate: Bool {
        state.documentInfo != nil && !state.instruction.trimmingCharacters(in: .whitespaces).isEmpty
            && !state.isPlanning && !state.isExecuting
    }

    private var canApply: Bool {
        state.documentInfo != nil && !state.isExecuting
            && (state.activePlan != nil || !state.appliedPlans.isEmpty)
    }

    // MARK: - Progress

    private var progressSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(state.progressMessage ?? "Working…")
                    .font(.caption)
                    .lineLimit(2)
                Spacer()
            }
            if let progress = state.ocrProgress, progress.total > 0 {
                ProgressView(value: Double(progress.done), total: Double(progress.total))
                    .tint(.blue)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - Plan

    private func planSection(_ plan: ModificationPlan) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader("Proposed plan", systemImage: "list.bullet.clipboard") {
                HStack(spacing: 6) {
                    Button("Details") { showDetails = true }
                        .buttonStyle(.link).font(.caption2)
                    Menu {
                        Button("Select all") {
                            state.enabledOperationIDs = Set(plan.operations.map(\.id))
                        }
                        Button("Select none") { state.enabledOperationIDs = [] }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .menuStyle(.borderlessButton)
                    .frame(width: 20)
                }
            }

            Text(plan.summary)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            ForEach(plan.warnings, id: \.self) { warning in
                InfoBanner(text: warning)
            }
            ForEach(state.planIssues.filter { $0.severity == .error }) { issue in
                InfoBanner(text: issue.message, color: .red, icon: "xmark.octagon")
            }
            ForEach(state.planIssues.filter { $0.severity == .warning }) { issue in
                InfoBanner(text: issue.message, color: .orange)
            }

            VStack(spacing: 5) {
                ForEach(plan.operations) { operation in
                    operationRow(operation)
                }
            }

            if plan.requiresReview {
                Text("Review is required before applying these changes.")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.55),
                    in: RoundedRectangle(cornerRadius: 8))
    }

    private func operationRow(_ operation: PlanOperation) -> some View {
        let enabled = state.enabledOperationIDs.contains(operation.id)
        return HStack(alignment: .top, spacing: 8) {
            Toggle("", isOn: Binding(
                get: { enabled },
                set: { _ in state.toggleOperation(operation.id) }
            ))
            .toggleStyle(.checkbox)
            .labelsHidden()

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(operation.displayTitle)
                        .font(.caption.weight(.semibold))
                        .strikethrough(!enabled)
                    if operation.requiresReview == true {
                        Badge(text: "review", color: .orange)
                    }
                }
                Text(operation.targetSummary)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                if let rationale = operation.rationale, !rationale.isEmpty {
                    Text(rationale)
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 0)
            Button {
                if let page = ModificationPlanValidator.targetPages(operation,
                                                                   pageCount: state.documentInfo?.pageCount ?? 1).first {
                    state.currentPage = page
                }
            } label: {
                Image(systemName: "arrow.up.forward.square").font(.caption2)
            }
            .buttonStyle(.borderless)
            .help("Show affected page")
        }
        .opacity(enabled ? 1 : 0.55)
        .padding(6)
        .background(Color(nsColor: .textBackgroundColor).opacity(0.5), in: RoundedRectangle(cornerRadius: 5))
    }

    // MARK: - Result & validation

    private func resultSection(_ result: ExecutionResult) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader("Validation & export", systemImage: "checkmark.shield")
            if let verification = result.verification {
                HStack(spacing: 6) {
                    StatusDot(color: verification.status == "passed" ? .green : .orange)
                    Text("Output validation \(verification.status)")
                        .font(.caption.weight(.semibold))
                    Spacer()
                    Badge(text: "\(verification.checks.count) checks",
                          color: verification.status == "passed" ? .green : .orange)
                }
                ForEach(verification.failures) { check in
                    InfoBanner(text: "\(check.name): \(check.detail)", color: .red, icon: "xmark.octagon")
                }
                ForEach(verification.warnings) { check in
                    InfoBanner(text: "\(check.name): \(check.detail)", color: .orange)
                }
            }
            if let comparison = result.comparison {
                Text(comparison.summaryText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Button {
                    state.exportOutput()
                } label: {
                    Label("Export PDF…", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button {
                    state.exportReport()
                } label: {
                    Label("Report", systemImage: "doc.text")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Spacer()
                Text(String(format: "%.1f s", result.duration))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if let output = result.outputURL as URL? {
                Text(output.lastPathComponent)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .padding(10)
        .background(Color.green.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
    }

    private var explanationSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionHeader("Explanation", systemImage: "text.bubble") {
                if state.isExplaining { ProgressView().controlSize(.mini) }
            }
            Text(state.explainText.isEmpty ? "Thinking…" : state.explainText)
                .font(.caption)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.blue.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    }

    private var historySection: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionHeader("AI history", systemImage: "clock.arrow.circlepath") {
                Button("All responses") { showHistory = true }
                    .buttonStyle(.link).font(.caption2)
            }
            ForEach(state.aiTurns.prefix(2)) { turn in
                VStack(alignment: .leading, spacing: 2) {
                    Text(turn.instruction).font(.caption2).lineLimit(1)
                    Text("\(turn.model) · \(String(format: "%.1f s", turn.duration)) · \(turn.responseSummary)")
                        .font(.system(size: 9)).foregroundStyle(.secondary).lineLimit(2)
                }
            }
        }
    }

    // MARK: - Log footer

    private var logFooter: some View {
        VStack(spacing: 0) {
            if let last = state.logs.last {
                HStack(spacing: 6) {
                    Image(systemName: last.level.symbol)
                        .foregroundStyle(last.level.color)
                        .font(.caption2)
                    Text(last.message)
                        .font(.system(size: 10, design: .monospaced))
                        .lineLimit(1)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Log") { state.showLogs = true }
                        .buttonStyle(.link)
                        .font(.caption2)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            } else {
                HStack {
                    Text("Ready").font(.caption2).foregroundStyle(.secondary)
                    Spacer()
                    Button("Log") { state.showLogs = true }
                        .buttonStyle(.link).font(.caption2)
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
            }
        }
    }
}

// MARK: - History sheet

struct AIResponseHistoryView: View {
    @EnvironmentObject private var state: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("AI response history").font(.headline)
                Spacer()
                Button("Done") { dismiss() }
            }
            .padding()
            Divider()
            List(state.aiTurns) { turn in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(turn.model).font(.caption.weight(.semibold))
                        Spacer()
                        Text(turn.date, style: .time).font(.caption2).foregroundStyle(.secondary)
                        Text(String(format: "%.1f s", turn.duration)).font(.caption2).foregroundStyle(.secondary)
                    }
                    Text(turn.instruction).font(.caption)
                    if let usage = turn.usage {
                        Text("tokens: \(usage.promptTokens ?? 0) in / \(usage.completionTokens ?? 0) out")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    DisclosureGroup("Raw response") {
                        Text(turn.rawResponse)
                            .font(.system(size: 10, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    .font(.caption2)
                }
                .padding(.vertical, 4)
            }
        }
        .frame(width: 640, height: 520)
    }
}
