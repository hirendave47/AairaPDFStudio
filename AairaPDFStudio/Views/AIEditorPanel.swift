import SwiftUI

struct AIEditorPanel: View {
    @EnvironmentObject private var state: AppState
    @State private var showDetails = false
    @State private var showHistory = false
    @State private var showAdvancedModel = false
    @State private var showPlanLimitations = false
    @State private var showPlanWarnings = false
    @State private var showPlanNotes = false
    @State private var expandedOperationID: String?

    private let examples = [
        "Remove the text “UNSIGNED CORRECTED DRAFT”",
        "Add page numbers at the bottom centre",
        "Add a DRAFT watermark at 10% opacity",
        "Add the footer “Confidential · Internal Review”"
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
                    if state.progressMessage != nil || state.isBusy {
                        progressSection
                    }
                    if !state.analysisText.isEmpty || state.isAnalyzing {
                        analysisSection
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
        .onChange(of: state.plan?.id) { _, _ in
            showPlanLimitations = false
            showPlanWarnings = false
            showPlanNotes = false
            expandedOperationID = nil
        }
        .sheet(isPresented: $showDetails) {
            if let plan = state.plan {
                OperationReviewView(
                    plan: plan,
                    issues: state.planIssues,
                    validation: state.validationReport,
                    rawResponse: state.planSource
                )
                .environmentObject(state)
            }
        }
        .sheet(isPresented: $showHistory) {
            AIResponseHistoryView()
                .environmentObject(state)
        }
        .alert("Confirm applying changes", isPresented: $state.requiresApplyConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Apply Anyway", role: .destructive) {
                state.confirmApplyPlan()
            }
        } message: {
            Text(state.applyConfirmationMessage)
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
            .accessibilityLabel("Refresh local AI models")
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
            .accessibilityLabel("Reasoning model selector")

            // Always show the oMLX OCR verification model selector on the front-end UI for higher accuracy.
            Menu {
                Button {
                    state.settingsStore.update {
                        $0.preferredOCREngine = "vision"
                        $0.ocrVerificationModel = ""
                    }
                } label: {
                    if state.settings.preferredOCREngine == "vision" {
                        Label("Apple Vision only", systemImage: "checkmark")
                    } else {
                        Text("Apple Vision only")
                    }
                }
                if !state.aiModels.isEmpty {
                    Divider()
                    ForEach(state.aiModels) { model in
                        Button {
                            state.settingsStore.update {
                                $0.preferredOCREngine = "hybrid"
                                $0.ocrVerificationModel = model.id
                            }
                        } label: {
                            if state.settings.preferredOCREngine == "hybrid"
                                && state.settings.ocrVerificationModel == model.id {
                                Label("Hybrid OCR: \(model.id)", systemImage: "checkmark")
                            } else {
                                Text("Hybrid OCR: \(model.id)")
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "doc.viewfinder")
                    Text(
                        state.settings.preferredOCREngine == "hybrid"
                            ? "OCR: Vision + \((state.settings.ocrVerificationModel.isEmpty ? "Auto oMLX" : state.settings.ocrVerificationModel))"
                            : (state.settings.preferredOCREngine == "tesseract" ? "OCR: Tesseract" : "OCR: Apple Vision")
                    )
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
            .accessibilityLabel("OCR engine and verification model selector")

            if showAdvancedModel {
                let visionModels = state.aiModels.filter(\.isVisionCapable)
                let otherModels = state.aiModels.filter { !$0.isVisionCapable }
                Menu {
                    Button {
                        state.setVisionModel("")
                    } label: {
                        if state.selectedVisionModel.isEmpty {
                            Label("None (OCR text only)", systemImage: "checkmark")
                        } else {
                            Text("None (OCR text only)")
                        }
                    }
                    if !visionModels.isEmpty {
                        Divider()
                        ForEach(visionModels) { model in
                            Button {
                                state.setVisionModel(model.id)
                            } label: {
                                if model.id == state.selectedVisionModel {
                                    Label(model.id, systemImage: "checkmark")
                                } else {
                                    Text(model.id)
                                }
                            }
                        }
                    }
                    if !otherModels.isEmpty {
                        Divider()
                        ForEach(otherModels) { model in
                            Button {
                                state.setVisionModel(model.id)
                            } label: {
                                if model.id == state.selectedVisionModel {
                                    Label(model.id, systemImage: "checkmark")
                                } else {
                                    Text(model.id)
                                }
                            }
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
                .accessibilityLabel("Vision model selector")
            }

            if state.documentInfo?.hasImages == true,
               !state.settings.ai.visionModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Toggle("Attach scanned page images", isOn: $state.attachPageImages)
                    .toggleStyle(.checkbox)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("Send up to 4 rendered page images up front alongside OCR text. Even when off, the agent can inspect individual pages on demand.")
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
            if state.instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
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
    }

    // MARK: - Actions

    private var actionSection: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    state.startGeneratePlan()
                } label: {
                    Label("Generate Plan", systemImage: "sparkles")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canGenerate)
                .keyboardShortcut(.return, modifiers: [.command])
                .help("Ask the local model to propose a validated modification plan (⌘↩)")

                if state.plan == nil && !state.appliedPlans.isEmpty {
                    Button {
                        state.requestApplyPlan()
                    } label: {
                        Label("Reapply", systemImage: "arrow.counterclockwise.circle")
                    }
                    .buttonStyle(.bordered)
                    .tint(.green)
                    .disabled(state.documentInfo == nil || state.isBusy)
                    .keyboardShortcut(.return, modifiers: [.command, .shift])
                    .help("Re-run the applied edit stack from the original PDF (⇧⌘↩)")
                }
            }
            HStack(spacing: 8) {
                Button {
                    state.startAnalyzeDocument()
                } label: {
                    Label("Analyze", systemImage: "doc.text.magnifyingglass")
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .disabled(state.documentInfo == nil || state.isBusy)
                .help("Summarize the document structure and key extracted content")

                Button {
                    state.startOCR()
                } label: {
                    Label("OCR", systemImage: "text.viewfinder")
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .disabled(state.documentInfo == nil || state.isBusy)
                .help("Recognise text on scanned pages")

                Button {
                    state.startExplainPlan()
                } label: {
                    Label("Explain", systemImage: "text.bubble")
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .disabled(state.plan == nil || state.isExplaining)
                .help("Explain the current modification plan in plain language")

                Spacer()

                if state.isBusy || state.isExplaining {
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
        return "\(enabled)/\(total) selected"
    }

    private var canGenerate: Bool {
        state.documentInfo != nil
            && !state.instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !state.isBusy
    }

    private var hasBlockingPlanError: Bool {
        state.planIssues.contains { issue in
            guard issue.severity == .error else { return false }
            guard let opID = issue.operationID else { return true }
            return state.enabledOperationIDs.contains(opID)
        }
    }

    private var canApplyActivePlan: Bool {
        guard state.documentInfo != nil, !state.isBusy, state.activePlan != nil else { return false }
        return !hasBlockingPlanError
    }

    private var isSideOutputOnlySelection: Bool {
        guard let active = state.activePlan else { return false }
        return !active.operations.contains { OperationCatalog.definition(for: $0.type)?.mutating == true }
    }

    private var applyButtonLabel: String {
        let count = state.activePlan?.operations.count ?? 0
        if count == 0 { return "Select an operation to apply" }
        if count == 1 { return "Apply 1 operation" }
        return "Apply \(count) operations"
    }

    // MARK: - Progress & Analysis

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

    private var analysisSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionHeader("Document analysis", systemImage: "doc.text.magnifyingglass") {
                if state.isAnalyzing {
                    ProgressView().controlSize(.mini)
                } else {
                    Button("Clear") { state.analysisText = "" }
                        .buttonStyle(.link)
                        .font(.caption2)
                }
            }
            Text(state.analysisText.isEmpty ? "Analyzing…" : state.analysisText)
                .font(.caption)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.purple.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - Plan

    private func planSection(_ plan: ModificationPlan) -> some View {
        let blockingErrors = state.planIssues.filter { $0.severity == .error }
        let warningMessages = plan.warnings + state.planIssues
            .filter { $0.severity == .warning }
            .map(\.message)
        let noteMessages = plan.notes + state.planIssues
            .filter { $0.severity == .info }
            .map(\.message)

        return VStack(alignment: .leading, spacing: 8) {
            SectionHeader("Proposed plan", systemImage: "list.bullet.clipboard") {
                HStack(spacing: 6) {
                    Button("Details") { showDetails = true }
                        .buttonStyle(.link).font(.caption2)
                    Menu {
                        Button("Select all") { state.setAllOperationsEnabled(true) }
                        Button("Select none") { state.setAllOperationsEnabled(false) }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .menuStyle(.borderlessButton)
                    .frame(width: 20)
                    .accessibilityLabel("Operation selection options")
                }
            }

            Text(plan.summary)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if isSideOutputOnlySelection {
                InfoBanner(
                    text: "Selected steps only produce separate side outputs (such as drafts, OCR exports, or calculations) and won’t edit the PDF pages in place.",
                    color: .blue,
                    icon: "info.circle.fill"
                )
            }

            ForEach(blockingErrors) { issue in
                InfoBanner(text: issue.message, color: .red, icon: "xmark.octagon.fill")
            }

            VStack(spacing: 5) {
                ForEach(plan.operations) { operation in
                    operationRow(operation)
                }
            }

            if !plan.limitations.isEmpty {
                advisoryDisclosure(
                    title: plan.limitations.count == 1 ? "1 limitation" : "\(plan.limitations.count) limitations",
                    items: plan.limitations,
                    color: .indigo,
                    icon: "exclamationmark.circle.fill",
                    isExpanded: $showPlanLimitations
                )
            }

            if !warningMessages.isEmpty {
                advisoryDisclosure(
                    title: warningMessages.count == 1 ? "1 warning" : "\(warningMessages.count) warnings",
                    items: warningMessages,
                    color: .orange,
                    icon: "exclamationmark.triangle.fill",
                    isExpanded: $showPlanWarnings
                )
            }

            if !noteMessages.isEmpty {
                advisoryDisclosure(
                    title: noteMessages.count == 1 ? "1 note" : "\(noteMessages.count) notes",
                    items: noteMessages,
                    color: .secondary,
                    icon: "note.text",
                    isExpanded: $showPlanNotes
                )
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                if plan.requiresReview {
                    Text("Review is required before applying these changes.")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
                Button {
                    state.requestApplyPlan()
                } label: {
                    Label(applyButtonLabel, systemImage: "checkmark.seal")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .disabled(!canApplyActivePlan)
                .keyboardShortcut(.return, modifiers: [.command, .shift])
                .help("Execute the selected operations and verify the output (⇧⌘↩)")
            }
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.55),
                    in: RoundedRectangle(cornerRadius: 8))
    }

    private func advisoryDisclosure(title: String,
                                    items: [String],
                                    color: Color,
                                    icon: String,
                                    isExpanded: Binding<Bool>) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    isExpanded.wrappedValue.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: icon)
                        .font(.caption2)
                        .foregroundStyle(color)
                    Text(title)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.primary)
                    if !isExpanded.wrappedValue, let preview = items.first {
                        Text("· \(preview)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: isExpanded.wrappedValue ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(color.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded.wrappedValue {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(items.enumerated()), id: \.offset) { _, message in
                        InfoBanner(text: message, color: color, icon: icon)
                    }
                }
            }
        }
    }

    private func operationRow(_ operation: PlanOperation) -> some View {
        let enabled = state.enabledOperationIDs.contains(operation.id)
        let isEditing = expandedOperationID == operation.id
        let isSelected = state.selectedOperationID == operation.id
        let opIssues = state.planIssues.filter { $0.operationID == operation.id && $0.severity != .info }

        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Toggle("", isOn: Binding(
                    get: { enabled },
                    set: { _ in state.toggleOperation(operation.id) }
                ))
                .toggleStyle(.checkbox)
                .labelsHidden()
                .accessibilityLabel("Include \(operation.displayTitle)")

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
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture {
                    state.focusOperation(operation)
                }

                HStack(spacing: 6) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            expandedOperationID = isEditing ? nil : operation.id
                        }
                        state.selectedOperationID = operation.id
                    } label: {
                        Image(systemName: isEditing ? "checkmark.circle.fill" : "pencil")
                            .font(.caption2)
                            .foregroundStyle(isEditing ? Color.accentColor : Color.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help(isEditing ? "Finish editing parameters" : "Edit parameters inline")
                    .accessibilityLabel("Edit \(operation.displayTitle) parameters")

                    Button {
                        state.focusOperation(operation)
                    } label: {
                        Image(systemName: "arrow.up.forward.square").font(.caption2)
                    }
                    .buttonStyle(.borderless)
                    .help("Show affected region on PDF")
                    .accessibilityLabel("Jump to affected page")
                }
            }

            if !opIssues.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(opIssues) { issue in
                        HStack(alignment: .top, spacing: 4) {
                            Image(systemName: issue.severity == .error ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                                .font(.system(size: 9))
                                .foregroundStyle(issue.severity == .error ? .red : .orange)
                            Text(issue.message)
                                .font(.system(size: 10))
                                .foregroundStyle(issue.severity == .error ? .red : .orange)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(.leading, 22)
            }

            if isEditing {
                Divider()
                OperationInlineEditor(operation: operation) { updated in
                    state.updateOperation(updated)
                }
                .padding(.top, 2)
            }
        }
        .opacity(enabled ? 1 : 0.55)
        .padding(7)
        .background(Color(nsColor: .textBackgroundColor).opacity(0.55), in: RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(
                    opIssues.contains(where: { $0.severity == .error })
                        ? Color.red.opacity(0.55)
                        : (isSelected || isEditing ? Color.accentColor.opacity(0.55) : Color.clear),
                    lineWidth: 1
                )
        )
    }

    // MARK: - Result & validation

    private func validationTint(_ report: ValidationReport?) -> Color {
        guard let report else { return .secondary }
        if report.failed { return .red }
        return report.warnings.isEmpty ? .green : .orange
    }

    private func resultSection(_ result: ExecutionResult) -> some View {
        let activeReport = state.validationReport ?? result.verification
        let tint = validationTint(activeReport)

        let hasRepairableIssues = (activeReport?.failures.isEmpty == false)
            || (activeReport?.warnings.isEmpty == false)
            || result.operations.contains(where: { $0.isWarning || $0.status == "error" })

        return VStack(alignment: .leading, spacing: 8) {
            SectionHeader("Validation & export", systemImage: "checkmark.shield") {
                HStack(spacing: 8) {
                    if hasRepairableIssues {
                        Button {
                            state.startFixExecutionIssuesWithAI()
                        } label: {
                            Label("Fix with AI", systemImage: "wand.and.stars")
                        }
                        .buttonStyle(.link)
                        .font(.caption2)
                        .disabled(state.isBusy)
                        .help("Ask the AI to inspect and repair the failed or warned edits")
                    }
                    Button("Re-validate") {
                        state.startRetryValidation()
                    }
                    .buttonStyle(.link)
                    .font(.caption2)
                    .disabled(state.isBusy)
                }
            }

            if let verification = activeReport {
                HStack(spacing: 6) {
                    StatusDot(color: tint)
                    Text("Output validation \(verification.status)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(verification.failed ? .red : .primary)
                    Spacer()
                    Badge(
                        text: "\(verification.passes.count)✓ \(verification.warnings.count)⚠ \(verification.failures.count)✕",
                        color: tint
                    )
                }
                if !verification.failures.isEmpty || !verification.warnings.isEmpty {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 4)], alignment: .leading, spacing: 4) {
                        ForEach(ValidationCategory.allCases) { category in
                            let catChecks = verification.checks(in: category)
                            if !catChecks.isEmpty {
                                let hasFail = catChecks.contains(where: \.isFailure)
                                let hasWarn = catChecks.contains(where: \.isWarning)
                                let badgeColor: Color = hasFail ? .red : (hasWarn ? .orange : .green)
                                Badge(text: category.title, color: badgeColor)
                            }
                        }
                    }
                }
                ForEach(verification.failures) { check in
                    let pageInfo = check.affectedPagesLabel.map { " · \($0)" } ?? ""
                    InfoBanner(
                        text: "[\(check.resolvedCategory.title)\(pageInfo)] \(check.name): \(check.detail)",
                        color: .red,
                        icon: "xmark.octagon"
                    )
                }
                ForEach(verification.warnings) { check in
                    let pageInfo = check.affectedPagesLabel.map { " · \($0)" } ?? ""
                    InfoBanner(
                        text: "[\(check.resolvedCategory.title)\(pageInfo)] \(check.name): \(check.detail)",
                        color: .orange
                    )
                }
                if verification.failed {
                    Text("Export is blocked because critical validation check(s) failed.")
                        .font(.caption2)
                        .foregroundStyle(.red)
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
                .disabled(!state.canExport)
                .help(state.canExport ? "Export the validated modified PDF" : "Blocked because validation failed")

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

            if !result.sideOutputs.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 5) {
                    Text("Additional outputs")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(result.sideOutputs, id: \.self) { fileURL in
                        HStack(spacing: 6) {
                            Image(systemName: "doc")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text(fileURL.lastPathComponent)
                                .font(.system(size: 10, design: .monospaced))
                                .lineLimit(1)
                            Spacer()
                            Button("Reveal") { state.revealSideOutput(fileURL) }
                                .buttonStyle(.link)
                                .font(.caption2)
                            Button("Save…") { state.exportSideOutput(fileURL) }
                                .buttonStyle(.link)
                                .font(.caption2)
                        }
                    }
                }
            }

            Text(result.outputURL.lastPathComponent)
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
        .padding(10)
        .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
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

// MARK: - Inline operation editor

private struct OperationInlineEditor: View {
    let operation: PlanOperation
    let onChange: (PlanOperation) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch operation.type {
            case "replace_text":
                labeledField("Pages", placeholder: "e.g. 1, 1-3, all", text: pageBinding)
                labeledField("Find", placeholder: "Exact text to replace", text: stringBinding(\.targetText))
                labeledField("Replace", placeholder: "New text", text: stringBinding(\.replacementText))
                HStack(spacing: 8) {
                    matchPicker
                    alignPicker
                }
                HStack(spacing: 8) {
                    labeledField("Font size", placeholder: "Auto", text: optionalDoubleBinding(\.fontSize))
                    labeledField("Text color", placeholder: "Auto", text: stringBinding(\.textColor))
                    labeledField("Fill", placeholder: "Auto", text: stringBinding(\.fill))
                }
            case "remove_text":
                labeledField("Pages", placeholder: "e.g. 1, 1-3, all", text: pageBinding)
                labeledField("Find", placeholder: "Exact text to remove", text: stringBinding(\.targetText))
                HStack(spacing: 8) {
                    matchPicker
                    labeledField("Fill", placeholder: "white", text: stringBinding(\.fill))
                }
            case "add_text":
                labeledField("Pages", placeholder: "e.g. 1, all", text: pageBinding)
                labeledField("Text", placeholder: "Text to insert", text: stringBinding(\.text))
                labeledField("Box", placeholder: "x0, y0, x1, y1 (pt)", text: rectBinding(\.bbox))
                HStack(spacing: 8) {
                    labeledField("Font size", placeholder: "11", text: optionalDoubleBinding(\.fontSize))
                    labeledField("Color", placeholder: "black", text: stringBinding(\.color))
                }
            case "redact_region":
                labeledField("Pages", placeholder: "e.g. 1, all", text: pageBinding)
                labeledField("Box", placeholder: "x0, y0, x1, y1 (pt)", text: rectBinding(\.bbox))
                labeledField("Fill", placeholder: "black", text: stringBinding(\.fill))
            case "add_watermark":
                labeledField("Pages", placeholder: "all", text: pageBinding)
                labeledField("Text", placeholder: "DRAFT", text: stringBinding(\.text))
                HStack(spacing: 8) {
                    labeledField("Opacity", placeholder: "0.18", text: optionalDoubleBinding(\.opacity))
                    labeledField("Angle", placeholder: "45", text: optionalDoubleBinding(\.rotation))
                    labeledField("Size", placeholder: "54", text: optionalDoubleBinding(\.fontSize))
                }
            case "add_header_footer":
                labeledField("Pages", placeholder: "all", text: pageBinding)
                labeledField("Header", placeholder: "Optional header", text: stringBinding(\.header))
                labeledField("Footer", placeholder: "Optional footer", text: stringBinding(\.footer))
            case "add_page_numbers":
                labeledField("Pages", placeholder: "all", text: pageBinding)
                HStack(spacing: 8) {
                    labeledField("Position", placeholder: "bottom_center", text: stringBinding(\.position))
                    labeledField("Start", placeholder: "1", text: optionalIntBinding(\.start))
                }
                labeledField("Format", placeholder: "{page} of {total}", text: stringBinding(\.format))
            case "add_annotation":
                labeledField("Pages", placeholder: "e.g. 1", text: pageBinding)
                Picker("Kind", selection: Binding(
                    get: { operation.annotation ?? "highlight" },
                    set: { value in mutate { $0.annotation = value } }
                )) {
                    Text("Highlight").tag("highlight")
                    Text("Underline").tag("underline")
                    Text("Note").tag("note")
                }
                .controlSize(.small)
                .font(.caption2)
                labeledField("Find", placeholder: "Target text", text: stringBinding(\.targetText))
                labeledField("Note", placeholder: "Optional note", text: stringBinding(\.note))
            case "rotate_pages":
                labeledField("Pages", placeholder: "e.g. 1, all", text: pageBinding)
                Picker("Angle", selection: Binding(
                    get: { operation.angle ?? 90 },
                    set: { value in mutate { $0.angle = value } }
                )) {
                    Text("90°").tag(90)
                    Text("180°").tag(180)
                    Text("270°").tag(270)
                }
                .pickerStyle(.segmented)
                .controlSize(.small)
            case "delete_pages", "extract_pages", "extract_text", "extract_tables":
                labeledField("Pages", placeholder: "e.g. 1, 2-3, all", text: pageBinding)
            case "reorder_pages":
                labeledField("Order", placeholder: "e.g. 2, 1, 3", text: orderBinding)
            case "split_document":
                labeledField("Every N pages", placeholder: "1", text: optionalIntBinding(\.every))
            case "crop_pages":
                labeledField("Pages", placeholder: "all", text: pageBinding)
                HStack(spacing: 8) {
                    labeledField("Margin (pt)", placeholder: "18", text: optionalDoubleBinding(\.margin))
                    labeledField("Crop box", placeholder: "x0, y0, x1, y1", text: rectBinding(\.box))
                }
            case "run_ocr":
                labeledField("Pages", placeholder: "all", text: pageBinding)
                HStack(spacing: 8) {
                    labeledField("Language", placeholder: "eng", text: stringBinding(\.language))
                    labeledField("DPI", placeholder: "300", text: optionalIntBinding(\.dpi))
                }
            case "add_searchable_text":
                labeledField("Language", placeholder: "eng", text: stringBinding(\.language))
            case "compress":
                HStack(spacing: 8) {
                    Picker("Profile", selection: Binding(
                        get: { operation.level ?? "lossless" },
                        set: { value in mutate { $0.level = value } }
                    )) {
                        ForEach(["lossless", "balanced", "screen", "ebook", "printer", "prepress"], id: \.self) { level in
                            Text(level).tag(level)
                        }
                    }
                    .controlSize(.small)
                    .font(.caption2)
                    labeledField("Quality", placeholder: "80", text: optionalIntBinding(\.imageQuality))
                }
            case "convert_amount_to_words":
                HStack(spacing: 8) {
                    labeledField("Amount", placeholder: "0.00", text: amountBinding)
                    labeledField("Currency", placeholder: "INR", text: stringBinding(\.currency))
                }
                Picker("System", selection: Binding(
                    get: { operation.system ?? "indian" },
                    set: { value in mutate { $0.system = value } }
                )) {
                    Text("Indian").tag("indian")
                    Text("International").tag("international")
                }
                .pickerStyle(.segmented)
                .controlSize(.small)
            case "generate_corrected_draft":
                labeledField("Title", placeholder: "Corrected Revision Draft", text: stringBinding(\.title))
                labeledField("Subtitle", placeholder: "Optional subtitle", text: stringBinding(\.subtitle))
                labeledField("Notes", placeholder: "Revision notes", text: stringBinding(\.notes))
            case "update_metadata":
                labeledField("Title", placeholder: "Document title", text: stringBinding(\.title))
                labeledField("Author", placeholder: "Author", text: stringBinding(\.author))
                labeledField("Subject", placeholder: "Subject", text: stringBinding(\.subject))
                labeledField("Keywords", placeholder: "Comma-separated", text: stringBinding(\.keywords))
            default:
                Text("Structured payload — open Details to inspect the full parameters.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var matchPicker: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Match").font(.system(size: 9)).foregroundStyle(.secondary)
            Picker("Match", selection: Binding(
                get: { operation.match ?? "exact" },
                set: { value in mutate { $0.match = value } }
            )) {
                Text("Exact").tag("exact")
                Text("Contains").tag("contains")
                Text("Regex").tag("regex")
            }
            .labelsHidden()
            .controlSize(.small)
        }
    }

    private var alignPicker: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Align").font(.system(size: 9)).foregroundStyle(.secondary)
            Picker("Align", selection: Binding(
                get: { Int(operation.align ?? 0) },
                set: { value in mutate { $0.align = Double(value) } }
            )) {
                Text("Left").tag(0)
                Text("Center").tag(1)
                Text("Right").tag(2)
            }
            .labelsHidden()
            .controlSize(.small)
        }
    }

    private func labeledField(_ label: String, placeholder: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.system(size: 9)).foregroundStyle(.secondary)
            TextField(placeholder, text: text)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .font(.caption2)
        }
    }

    private func mutate(_ edit: (inout PlanOperation) -> Void) {
        var copy = operation
        edit(&copy)
        onChange(copy)
    }

    private var pageBinding: Binding<String> {
        Binding(
            get: { operation.editablePageText },
            set: { raw in
                mutate { op in
                    guard let spec = PageSpec.fromUserInput(raw) else {
                        op.page = nil
                        op.pages = nil
                        return
                    }
                    if op.type == "replace_text", case .single(let num) = spec {
                        op.page = num
                        op.pages = nil
                    } else {
                        op.page = nil
                        op.pages = spec
                    }
                }
            }
        )
    }

    private func stringBinding(_ keyPath: WritableKeyPath<PlanOperation, String?>) -> Binding<String> {
        Binding(
            get: { operation[keyPath: keyPath] ?? "" },
            set: { raw in
                mutate { op in
                    if keyPath == \.replacementText && op.type == "replace_text" {
                        op[keyPath: keyPath] = raw
                    } else {
                        op[keyPath: keyPath] = raw.isEmpty ? nil : raw
                    }
                }
            }
        )
    }

    private func optionalDoubleBinding(_ keyPath: WritableKeyPath<PlanOperation, Double?>) -> Binding<String> {
        Binding(
            get: {
                guard let value = operation[keyPath: keyPath] else { return "" }
                return value.rounded() == value ? String(Int(value)) : String(value)
            },
            set: { raw in
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                mutate { op in
                    if trimmed.isEmpty {
                        op[keyPath: keyPath] = nil
                    } else if let parsed = Double(trimmed), parsed.isFinite {
                        op[keyPath: keyPath] = parsed
                    }
                }
            }
        )
    }

    private func optionalIntBinding(_ keyPath: WritableKeyPath<PlanOperation, Int?>) -> Binding<String> {
        Binding(
            get: { operation[keyPath: keyPath].map(String.init) ?? "" },
            set: { raw in
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                mutate { op in
                    if trimmed.isEmpty {
                        op[keyPath: keyPath] = nil
                    } else if let parsed = Int(trimmed) {
                        op[keyPath: keyPath] = parsed
                    }
                }
            }
        )
    }

    private func rectBinding(_ keyPath: WritableKeyPath<PlanOperation, [Double]?>) -> Binding<String> {
        Binding(
            get: {
                guard let rect = operation[keyPath: keyPath], !rect.isEmpty else { return "" }
                return rect.map { $0.rounded() == $0 ? String(Int($0)) : String(format: "%.1f", $0) }
                    .joined(separator: ", ")
            },
            set: { raw in
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                mutate { op in
                    if trimmed.isEmpty {
                        op[keyPath: keyPath] = nil
                        return
                    }
                    let parts = trimmed.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                    if parts.count == 4, parts.allSatisfy(\.isFinite) {
                        op[keyPath: keyPath] = parts
                    }
                }
            }
        )
    }

    private var orderBinding: Binding<String> {
        Binding(
            get: { (operation.order ?? []).map(String.init).joined(separator: ", ") },
            set: { raw in
                let parts = raw.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
                mutate { $0.order = parts.isEmpty ? nil : parts }
            }
        )
    }

    private var amountBinding: Binding<String> {
        Binding(
            get: { operation.amount?.displayString ?? "" },
            set: { raw in
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                mutate { op in
                    if trimmed.isEmpty {
                        op.amount = nil
                    } else if let num = Double(trimmed), num.isFinite {
                        op.amount = .double(num)
                    } else {
                        op.amount = .string(trimmed)
                    }
                }
            }
        )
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
