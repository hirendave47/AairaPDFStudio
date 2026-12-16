import SwiftUI

struct OperationReviewView: View {
    let plan: ModificationPlan
    let issues: [PlanIssue]
    let validation: ValidationReport?
    let rawResponse: String

    @EnvironmentObject private var state: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var tab = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Review modification plan").font(.headline)
                    Text(plan.summary).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding()
            Divider()
            Picker("", selection: $tab) {
                Text("Operations").tag(0)
                Text("Validation").tag(1)
                Text("Raw JSON").tag(2)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(10)
            .accessibilityLabel("Plan review tabs")

            if tab == 0 {
                operationsList
            } else if tab == 1 {
                validationList
            } else {
                ScrollView {
                    Text(rawResponse)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                }
            }
        }
        .frame(width: 720, height: 560)
    }

    private var operationsList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if !issues.isEmpty {
                    ForEach(issues) { issue in
                        InfoBanner(
                            text: issue.message,
                            color: issue.severity == .error ? .red
                                : (issue.severity == .warning ? .orange : .blue),
                            icon: issue.severity == .error ? "xmark.octagon"
                                : (issue.severity == .warning ? "exclamationmark.triangle" : "info.circle")
                        )
                    }
                }
                if !plan.limitations.isEmpty {
                    ForEach(plan.limitations, id: \.self) { limitation in
                        InfoBanner(text: limitation, color: .indigo, icon: "exclamationmark.circle.fill")
                    }
                }
                if !plan.warnings.isEmpty {
                    ForEach(plan.warnings, id: \.self) { warning in
                        InfoBanner(text: warning)
                    }
                }
                if !plan.notes.isEmpty {
                    ForEach(plan.notes, id: \.self) { note in
                        InfoBanner(text: note, color: .secondary, icon: "note.text")
                    }
                }
                ForEach(plan.operations) { operation in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(operation.id)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                            Text(operation.displayTitle)
                                .font(.caption.weight(.semibold))
                            Spacer()
                            if operation.requiresReview == true {
                                Badge(text: "requires review", color: .orange)
                            }
                            Badge(text: operation.type, color: .blue)
                        }
                        Text(operation.targetSummary)
                            .font(.caption2)
                            .textSelection(.enabled)
                        if let rationale = operation.rationale {
                            Text(rationale).font(.caption2).foregroundStyle(.secondary)
                        }
                        let pages = ModificationPlanValidator.targetPages(operation, pageCount: pageCount)
                        Text("Affected pages: \(pages.isEmpty ? "none" : pages.map(String.init).joined(separator: ", "))")
                            .font(.caption2).foregroundStyle(.tertiary)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                }
            }
            .padding()
        }
    }

    private var pageCount: Int {
        state.documentInfo?.pageCount ?? plan.operations.compactMap(\.page).max() ?? 1
    }

    @ViewBuilder
    private var validationList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if let validation {
                    let badgeColor: Color = validation.failed ? .red
                        : (validation.warnings.isEmpty ? .green : .orange)
                    HStack(spacing: 8) {
                        Badge(text: validation.status.capitalized, color: badgeColor)
                        Text("\(validation.passes.count) passed · \(validation.warnings.count) warning(s) · \(validation.failures.count) failed")
                            .font(.caption)
                        if let ms = validation.durationMS {
                            Text(String(format: "(%.0f ms)", ms))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if let sha = validation.sha256 {
                            Text(String(sha.prefix(20)) + "…")
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                    ForEach(ValidationCategory.allCases) { category in
                        let catChecks = validation.checks(in: category)
                        if !catChecks.isEmpty {
                            let catFail = catChecks.contains(where: \.isFailure)
                            let catWarn = catChecks.contains(where: \.isWarning)
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 6) {
                                    Image(systemName: category.systemImage)
                                        .font(.caption)
                                        .foregroundStyle(catFail ? .red : (catWarn ? .orange : .green))
                                    Text(category.title)
                                        .font(.caption.weight(.semibold))
                                    Badge(
                                        text: catFail ? "Failed" : (catWarn ? "Warning" : "Passed"),
                                        color: catFail ? .red : (catWarn ? .orange : .green)
                                    )
                                }
                                ForEach(catChecks) { check in
                                    HStack(alignment: .top, spacing: 8) {
                                        Image(systemName: check.isFailure ? "xmark.octagon.fill"
                                              : (check.isWarning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"))
                                            .foregroundStyle(check.isFailure ? .red : (check.isWarning ? .orange : .green))
                                        VStack(alignment: .leading, spacing: 2) {
                                            HStack(spacing: 5) {
                                                Text(check.name).font(.caption.weight(.medium))
                                                if check.isFailure {
                                                    Badge(text: "critical", color: .red)
                                                } else if check.isWarning {
                                                    Badge(text: "warning", color: .orange)
                                                }
                                                if let pagesLabel = check.affectedPagesLabel {
                                                    Badge(text: pagesLabel, color: .secondary)
                                                }
                                            }
                                            if !check.detail.isEmpty {
                                                Text(check.detail)
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                                    .textSelection(.enabled)
                                            }
                                        }
                                        Spacer()
                                    }
                                    .padding(.leading, 8)
                                }
                            }
                            .padding(8)
                            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                } else {
                    Text("Validation runs automatically after the plan is applied.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding()
        }
    }
}
