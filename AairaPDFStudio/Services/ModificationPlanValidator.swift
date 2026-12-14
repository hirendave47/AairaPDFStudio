import Foundation

enum ModificationPlanValidator {
    private static let pageOperations: Set<String> = [
        "remove_text", "replace_text", "add_text", "add_page_numbers", "add_watermark",
        "add_header_footer", "add_annotation", "rotate_pages", "delete_pages",
        "extract_pages", "crop_pages"
    ]

    static func validate(_ plan: ModificationPlan,
                         document: PDFDocumentInfo,
                         ocrAvailable: Bool) -> [PlanIssue] {
        var issues: [PlanIssue] = []

        if plan.operations.isEmpty {
            issues.append(.init(severity: .error, message: "The plan contains no operations.", operationID: nil))
        }
        if plan.operations.count > 60 {
            issues.append(.init(severity: .error, message: "The plan contains \(plan.operations.count) operations; the limit is 60.", operationID: nil))
        }

        var seenIDs = Set<String>()
        for operation in plan.operations {
            let id = operation.id
            if seenIDs.contains(id) {
                issues.append(.init(severity: .error, message: "Duplicate operation id “\(id)”.", operationID: id))
            }
            seenIDs.insert(id)

            guard let definition = OperationCatalog.definition(for: operation.type) else {
                issues.append(.init(severity: .error,
                                    message: "Unsupported operation type “\(operation.type)”. No code is executed for unknown operations.",
                                    operationID: id))
                continue
            }

            issues.append(contentsOf: validateParameters(operation, definition: definition,
                                                         document: document))
            issues.append(contentsOf: validateSemantics(operation, definition: definition,
                                                        document: document,
                                                        ocrAvailable: ocrAvailable))
        }

        if plan.operations.contains(where: { $0.type == "remove_text" || $0.type == "delete_pages" }) {
            issues.append(.init(severity: .info,
                                message: "The plan includes destructive edits. Review each targeted page before applying.",
                                operationID: nil))
        }
        if document.signatures.signed {
            issues.append(.init(severity: .warning,
                                message: "This document is digitally signed. Applying changes will invalidate the existing signature and a fresh authorisation will be required.",
                                operationID: nil))
        }
        return issues
    }

    private static func validateParameters(_ operation: PlanOperation,
                                           definition: OperationDefinition,
                                           document: PDFDocumentInfo) -> [PlanIssue] {
        var issues: [PlanIssue] = []
        let id = operation.id

        for parameter in definition.parameters where parameter.required {
            if !hasValue(parameter.name, operation: operation) {
                issues.append(.init(severity: .error,
                                    message: "Operation “\(definition.title)” is missing required parameter “\(parameter.name)”.",
                                    operationID: id))
            }
        }

        if pageOperations.contains(operation.type), operation.page == nil, operation.pages == nil {
            issues.append(.init(severity: .error,
                                message: "Operation “\(definition.title)” must specify a page or pages.",
                                operationID: id))
        }

        let pages = targetPages(operation, pageCount: document.pageCount)
        if pageOperations.contains(operation.type), pages.isEmpty,
           operation.page != nil || operation.pages != nil {
            issues.append(.init(severity: .error,
                                message: "The selected page range is outside this \(document.pageCount)-page document.",
                                operationID: id))
        }

        if let angle = operation.angle, angle % 90 != 0 {
            issues.append(.init(severity: .error,
                                message: "Rotation must be a multiple of 90 degrees (received \(angle)).",
                                operationID: id))
        }

        if let bbox = operation.bbox {
            if bbox.count != 4 {
                issues.append(.init(severity: .error, message: "Bounding boxes need four coordinates.", operationID: id))
            } else if bbox[2] <= bbox[0] || bbox[3] <= bbox[1] {
                issues.append(.init(severity: .error, message: "Bounding box has no area: \(bbox).", operationID: id))
            } else if let page = document.pages.first(where: { $0.number == pages.first }) {
                let tolerance = 2.0
                if bbox[0] < -tolerance || bbox[1] < -tolerance
                    || bbox[2] > page.width + tolerance || bbox[3] > page.height + tolerance {
                    issues.append(.init(severity: .warning,
                                        message: "Bounding box extends beyond the page (\(Int(page.width))×\(Int(page.height)) pt).",
                                        operationID: id))
                }
            }
        }

        if let order = operation.order {
            let expected = Set(1...max(1, document.pageCount))
            if Set(order) != expected || order.count != document.pageCount {
                issues.append(.init(severity: .error,
                                    message: "Reordering must list each of the \(document.pageCount) pages exactly once.",
                                    operationID: id))
            }
        }

        if let match = operation.match, !["exact", "contains", "regex"].contains(match) {
            issues.append(.init(severity: .warning,
                                message: "Unknown match mode “\(match)”; the engine will use exact matching.",
                                operationID: id))
        }

        if let output = operation.output, !output.isEmpty {
            issues.append(.init(severity: .error,
                                message: "Plans may not choose filesystem paths. The app assigns outputs inside its private workspace.",
                                operationID: id))
        }
        if let files = operation.files, !files.isEmpty {
            issues.append(.init(severity: .error,
                                message: "Merging external files is not permitted from an AI plan; use the import controls.",
                                operationID: id))
        }
        return issues
    }

    private static func validateSemantics(_ operation: PlanOperation,
                                          definition: OperationDefinition,
                                          document: PDFDocumentInfo,
                                          ocrAvailable: Bool) -> [PlanIssue] {
        var issues: [PlanIssue] = []
        let id = operation.id
        let pages = targetPages(operation, pageCount: document.pageCount)

        if definition.requiresTextLayer {
            let scannedPages = document.pages.filter { pages.contains($0.number) && $0.classification == "scanned" }
            if !scannedPages.isEmpty {
                issues.append(.init(severity: .error,
                                    message: "“\(definition.title)” needs a text layer; pages \(scannedPages.map(\.number)) are scanned images. Use remove_text plus add_text instead.",
                                    operationID: id))
            }
        }

        if operation.type == "remove_text" {
            let target = operation.targetText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if target.count < 2 {
                issues.append(.init(severity: .error, message: "The text to remove is empty or too short.", operationID: id))
            }
            let missing = document.pages.filter { pages.contains($0.number) && !$0.hasText }
            if !missing.isEmpty && !ocrAvailable {
                issues.append(.init(severity: .warning,
                                    message: "Pages \(missing.map(\.number)) have no text layer and Tesseract/Apple Vision is unavailable; the text cannot be located.",
                                    operationID: id))
            }
        }

        if operation.type == "replace_text" {
            if (operation.replacementText ?? "").isEmpty {
                issues.append(.init(severity: .warning, message: "Replacement text is empty; use remove_text instead.", operationID: id))
            }
            if document.signatures.signed {
                issues.append(.init(severity: .warning,
                                    message: "Replacing values in a signed document requires a clearly marked revision and fresh authorisation.",
                                    operationID: id))
            }
        }

        if operation.type == "fill_form" && document.formFields.isEmpty {
            issues.append(.init(severity: .warning,
                                message: "This document has no editable form fields, so fill_form will not change anything.",
                                operationID: id))
        }

        if operation.type == "recalculate_totals" && operation.calculation == nil {
            issues.append(.init(severity: .error,
                                message: "recalculate_totals requires a “calculation” object with line items.",
                                operationID: id))
        }

        if operation.type == "add_watermark" || operation.type == "remove_text" {
            if document.signatures.signed {
                issues.append(.init(severity: .warning,
                                    message: "Changing visible content on a signed record requires a transparent correction note.",
                                    operationID: id))
            }
        }
        return issues
    }

    private static func hasValue(_ name: String, operation: PlanOperation) -> Bool {
        switch name {
        case "pages": return operation.pages != nil || operation.page != nil
        case "page": return operation.page != nil || operation.pages != nil
        case "target_text": return !(operation.targetText ?? "").isEmpty
        case "replacement_text": return operation.replacementText != nil
        case "text": return !(operation.text ?? "").isEmpty
        case "angle": return operation.angle != nil
        case "order": return !(operation.order ?? []).isEmpty
        case "fields": return !(operation.fields ?? [:]).isEmpty
        case "files": return !(operation.files ?? []).isEmpty
        case "calculation": return operation.calculation != nil
        default: return true
        }
    }

    static func targetPages(_ operation: PlanOperation, pageCount: Int) -> [Int] {
        if let pages = operation.pages { return pages.pageNumbers(pageCount: pageCount) }
        if let page = operation.page {
            return (1...max(1, pageCount)).contains(page) ? [page] : []
        }
        return Array(1...max(1, pageCount))
    }
}
