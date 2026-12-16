import CoreGraphics
import Foundation
import XCTest
@testable import Aaira_PDF_Studio

private final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class AairaPDFStudioTests: XCTestCase {
    private func sampleDocument(pageCount: Int = 2,
                                signed: Bool = false,
                                restricted: Bool = false,
                                scannedPages: Set<Int> = [],
                                texts: [String: String] = ["1": "Invoice DRAFT total 100.00", "2": "Appendix"]) -> PDFDocumentInfo {
        let pages = (1...pageCount).map { number in
            let scanned = scannedPages.contains(number)
            return PDFPageInfo(
                number: number,
                width: 595,
                height: 842,
                orientation: "portrait",
                rotation: 0,
                mediaBox: [0, 0, 595, 842],
                cropBox: [0, 0, 595, 842],
                hasText: !scanned,
                textLength: scanned ? 0 : (texts[String(number)]?.count ?? 0),
                imageCount: scanned ? 1 : 0,
                imageAreaRatio: scanned ? 0.98 : 0.0,
                estimatedImageDpi: scanned ? 300 : nil,
                images: nil,
                hasVectorDrawings: false,
                annotationCount: 0,
                annotations: nil,
                linkCount: 0,
                links: nil,
                classification: scanned ? "scanned" : "text",
                error: nil
            )
        }
        return PDFDocumentInfo(
            path: "/tmp/sample.pdf",
            fileSize: 4096,
            sha256: String(repeating: "a", count: 64),
            pdfVersion: "1.7",
            pageCount: pageCount,
            pageSizeMixed: false,
            documentClassification: scannedPages.count == pageCount ? "scanned" : "text",
            hasTextLayer: scannedPages.count < pageCount,
            hasImages: !scannedPages.isEmpty,
            totalTextLength: 40,
            pages: pages,
            fonts: [],
            formFields: [],
            bookmarks: [],
            metadata: [:],
            permissions: PDFPermissions(
                encrypted: restricted,
                restricted: restricted,
                canPrint: true,
                canCopy: true,
                canAnnotate: !restricted,
                canModify: !restricted,
                linearized: false
            ),
            signatures: PDFSignatureInfo(
                hasSignatureFields: signed,
                signed: signed,
                fieldNames: signed ? ["Sig1"] : [],
                detail: nil
            ),
            encrypted: restricted,
            pageTexts: texts,
            secondaryVerification: nil
        )
    }

    private func mockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: config)
    }

    func testAIModelSnakeCaseDecodingAndNoHardcodedDefault() throws {
        XCTAssertEqual(AIConfig().reasoningModel, "")
        let json = """
        {"id":"qwen-vl-7b","owned_by":"local","model_type":"vlm","max_model_len":65536}
        """
        let model = try JSONDecoder().decode(AIModel.self, from: Data(json.utf8))
        XCTAssertEqual(model.ownedBy, "local")
        XCTAssertEqual(model.modelType, "vlm")
        XCTAssertEqual(model.maxModelLen, 65536)
        XCTAssertTrue(model.isVisionCapable)
    }

    func testPlanDecodingCapturesUnknownKeysAndRequiresOperations() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase

        let missingOps = Data(#"{"summary":"Oops"}"#.utf8)
        XCTAssertThrowsError(try decoder.decode(ModificationPlan.self, from: missingOps))

        let withExtra = Data(#"{"summary":"Test","operations":[{"id":"op-1","type":"remove_text","pages":1,"target_text":"DRAFT","bogus_field":123}]}"#.utf8)
        let plan = try decoder.decode(ModificationPlan.self, from: withExtra)
        XCTAssertEqual(plan.operations.first?.unknownKeys, ["bogusField"])

        let issues = ModificationPlanValidator.validate(plan, document: sampleDocument(), ocrAvailable: true)
        XCTAssertTrue(issues.contains { $0.severity == .error && $0.message.contains("unsupported parameter") })
    }

    func testValidatorRejectsOutOfRangeMalformedAndDeleteAllWhileAllowingRestrictedPDF() {
        let doc = sampleDocument(pageCount: 2, restricted: false)

        var badRange = PlanOperation(id: "op-1", type: "rotate_pages")
        badRange.pages = .string("1-5,bad")
        badRange.angle = 90
        let rangeIssues = ModificationPlanValidator.validate(
            ModificationPlan(summary: "Rotate", operations: [badRange]),
            document: doc,
            ocrAvailable: true
        )
        XCTAssertTrue(rangeIssues.contains { $0.severity == .error && $0.message.contains("out of range") })
        XCTAssertTrue(rangeIssues.contains { $0.severity == .error && $0.message.contains("Malformed") })

        var deleteAll = PlanOperation(id: "op-2", type: "delete_pages")
        deleteAll.pages = .string("1-2")
        let deleteIssues = ModificationPlanValidator.validate(
            ModificationPlan(summary: "Delete", operations: [deleteAll]),
            document: doc,
            ocrAvailable: true
        )
        XCTAssertTrue(deleteIssues.contains { $0.severity == .error && $0.message.contains("every page") })

        var validRotate = PlanOperation(id: "op-3", type: "rotate_pages")
        validRotate.pages = .single(1)
        validRotate.angle = 90
        let restrictedIssues = ModificationPlanValidator.validate(
            ModificationPlan(summary: "Rotate", operations: [validRotate]),
            document: sampleDocument(pageCount: 2, restricted: true),
            ocrAvailable: true
        )
        // Permission-restricted PDFs are no longer blocked at plan-validation time.
        XCTAssertFalse(restrictedIssues.contains { $0.severity == .error })
    }

    func testValidatorBlocksMergeFromAIPlanButAllowsUserInitiated() {
        var merge = PlanOperation(id: "m-1", type: "merge_documents")
        merge.files = ["/tmp/extra.pdf"]
        let plan = ModificationPlan(summary: "Merge", operations: [merge])

        let aiIssues = ModificationPlanValidator.validate(plan, document: sampleDocument(), ocrAvailable: true, allowUserPaths: false)
        XCTAssertTrue(aiIssues.contains { $0.severity == .error })

        let uiIssues = ModificationPlanValidator.validate(plan, document: sampleDocument(), ocrAvailable: true, allowUserPaths: true)
        XCTAssertFalse(uiIssues.contains { $0.severity == .error })
    }

    func testVisionRectFlipsBottomLeftToTopLeft() {
        let box = CGRect(x: 0.1, y: 0.8, width: 0.5, height: 0.1)
        let rect = OCRService.visionRectToPDFTopLeft(box, pageSize: CGSize(width: 600, height: 800))
        XCTAssertEqual(rect.origin.x, 60, accuracy: 0.01)
        XCTAssertEqual(rect.origin.y, 80, accuracy: 0.01)   // (1.0 - 0.9) * 800
        XCTAssertEqual(rect.width, 300, accuracy: 0.01)
        XCTAssertEqual(rect.height, 80, accuracy: 0.01)
    }

    func testTesseractLanguageMapping() {
        XCTAssertEqual(AppState.tesseractLanguage(from: ["en-US"]), "eng")
        XCTAssertEqual(AppState.tesseractLanguage(from: ["hi-IN", "gu-IN"]), "hin+guj")
        XCTAssertEqual(AppState.tesseractLanguage(from: ["zh-Hant-TW"]), "chi_tra")
        XCTAssertEqual(AppState.tesseractLanguage(from: ["zh-Hans"]), "chi_sim")
        XCTAssertEqual(AppState.tesseractLanguage(from: []), "eng")
    }

    func testCombinePlansAssignsUniqueIDsAcrossSteps() {
        var first = PlanOperation(id: "op-1", type: "rotate_pages")
        first.pages = .single(1)
        first.angle = 90
        var second = PlanOperation(id: "op-1", type: "add_watermark")
        second.pages = .string("all")
        second.text = "COPY"
        let combined = AppState.combinePlans([
            ModificationPlan(summary: "Step 1", operations: [first]),
            ModificationPlan(summary: "Step 2", operations: [second])
        ], summary: "Step 2")
        XCTAssertEqual(Set(combined.operations.map(\.id)).count, 2)
    }

    func testAppLoggerSanitizesSecretsUsersAndDocumentText() {
        let raw = #"Authorization: Bearer secret-token-123 at /Users/alice/docs/inv.pdf {"target_text":"CONFIDENTIAL"}"#
        let clean = AppLogger.sanitize(raw, allowDocumentText: false)
        XCTAssertFalse(clean.contains("secret-token-123"))
        XCTAssertFalse(clean.contains("/Users/alice"))
        XCTAssertFalse(clean.contains("CONFIDENTIAL"))
    }

    func testOMLXClientListsModelsAndRejectsRemoteWhenLocalOnly() async throws {
        var config = AIConfig()
        config.baseURLString = "http://127.0.0.1:8000/v1"
        config.reasoningModel = "demo-model"

        MockURLProtocol.handler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            let payload = #"{"data":[{"id":"demo-model","model_type":"llm","max_model_len":32768}]}"#
            return (response, Data(payload.utf8))
        }

        let client = OMLXClient(config: config, localOnly: true, session: mockSession())
        let models = try await client.listModels()
        XCTAssertEqual(models.map(\.id), ["demo-model"])

        var remote = config
        remote.baseURLString = "https://example.com/v1"
        let blockedClient = OMLXClient(config: remote, localOnly: true, session: mockSession())
        do {
            _ = try await blockedClient.listModels()
            XCTFail("Expected remote_blocked failure")
        } catch let failure as EngineFailure {
            XCTAssertEqual(failure.code, "remote_blocked")
        }
    }

    func testOMLXClientRetriesWithoutThinkingParameter() async throws {
        var config = AIConfig()
        config.baseURLString = "http://127.0.0.1:8000/v1"
        config.reasoningModel = "demo-model"

        var calls = 0
        MockURLProtocol.handler = { request in
            calls += 1
            if calls == 1 {
                let response = HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!
                return (response, Data(#"{"error":"unknown field chat_template_kwargs"}"#.utf8))
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            let payload = #"{"model":"demo-model","choices":[{"message":{"content":"ok"}}],"usage":{"prompt_tokens":10,"completion_tokens":2,"total_tokens":12}}"#
            return (response, Data(payload.utf8))
        }

        let client = OMLXClient(config: config, localOnly: true, session: mockSession())
        let result = try await client.chat(messages: [.user("hi")])
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(result.content, "ok")
        XCTAssertEqual(result.usage?.totalTokens, 12)
    }

    func testPythonMinimumVersionCheck() {
        XCTAssertTrue(DependencyManager.isPythonSupported("Python 3.11.0"))
        XCTAssertTrue(DependencyManager.isPythonSupported("Python 3.13.18"))
        XCTAssertFalse(DependencyManager.isPythonSupported("Python 3.9.6"))
        XCTAssertFalse(DependencyManager.isPythonSupported("Python 3.10.14"))
    }

    func testNormalizeFoldsCrossOperationDescriptiveFieldsAndFlagsFunctionalOnes() {
        var removeOp = PlanOperation(id: "operation-001", type: "remove_text")
        removeOp.targetText = "UNSIGNED CORRECTED DRAFT"
        removeOp.title = "Remove draft stamp"
        removeOp.notes = "Uses pixel redaction"
        removeOp.header = "   "

        var draftOp = PlanOperation(id: "operation-002", type: "generate_corrected_draft")
        draftOp.title = "Revised Invoice"
        draftOp.subtitle = "Unsigned"
        draftOp.notes = "Updated tax"

        let normalized = AIPlanner.normalize(ModificationPlan(summary: "Test", operations: [removeOp, draftOp]))
        let first = normalized.operations[0]
        XCTAssertNil(first.title)
        XCTAssertNil(first.notes)
        XCTAssertNil(first.header)
        XCTAssertEqual(first.rationale, "Remove draft stamp — Uses pixel redaction")
        XCTAssertEqual(first.disallowedEncodedFields(allowed: OperationCatalog.allowedFields(for: "remove_text")!), [])

        let second = normalized.operations[1]
        XCTAssertEqual(second.title, "Revised Invoice")
        XCTAssertEqual(second.subtitle, "Unsigned")
        XCTAssertEqual(second.notes, "Updated tax")

        var badOp = PlanOperation(id: "operation-003", type: "remove_text")
        badOp.targetText = "DRAFT"
        badOp.angle = 90
        XCTAssertEqual(badOp.disallowedEncodedFields(allowed: OperationCatalog.allowedFields(for: "remove_text")!), ["angle"])
    }

    func testPlanJSONSchemaUsesStrictPerOperationBranches() throws {
        let schema = OperationCatalog.planJSONSchema()
        XCTAssertTrue(JSONSerialization.isValidJSONObject(schema))
        let props = try XCTUnwrap(schema["properties"] as? [String: Any])
        let ops = try XCTUnwrap(props["operations"] as? [String: Any])
        let items = try XCTUnwrap(ops["items"] as? [String: Any])
        let branches = try XCTUnwrap(items["anyOf"] as? [[String: Any]])
        XCTAssertEqual(branches.count, OperationCatalog.definitions.count - 1)

        var seen: Set<String> = []
        for branch in branches {
            XCTAssertEqual(branch["additionalProperties"] as? Bool, false)
            let branchProps = try XCTUnwrap(branch["properties"] as? [String: Any])
            let typeSpec = try XCTUnwrap(branchProps["type"] as? [String: Any])
            let opType = try XCTUnwrap((typeSpec["enum"] as? [String])?.first)
            seen.insert(opType)
            let expected = try XCTUnwrap(OperationCatalog.allowedFields(for: opType))
                .subtracting(["output", "files"])
            XCTAssertEqual(Set(branchProps.keys), expected)
            if opType == "remove_text" {
                let required = Set(try XCTUnwrap(branch["required"] as? [String]))
                XCTAssertEqual(required, ["id", "type", "pages", "target_text"])
                XCTAssertNil(branchProps["format"])
                XCTAssertNil(branchProps["title"])
                XCTAssertNil(branchProps["notes"])
            }
        }
        XCTAssertFalse(seen.contains("merge_documents"))
    }

    func testDecodePlanHandlesThinkingTagsFencesTrailingCommasAndRawNewlines() throws {
        let planner = AIPlanner(client: OMLXClient(config: AIConfig(), session: mockSession()))
        let raw = """
        <think>First check {"pages": "all"} so we do not miss DRAFT.</think>
        Here is the draft note {ignore me} followed by the JSON:
        ```json
        {
          "schema_version": 1.0,
          "summary": "Update invoice
        total",
          "warnings": "Check stamp manually",
          "operations": [
            {
              "id": 1,
              "type": "replace_text",
              "page": "all",
              "target_text": 100,
              "replacement_text": 250.5,
              "align": "right",
              "bbox": {"x0": 10, "y0": 20, "x1": 110, "y1": 40},
              "unused_null": null,
            },
          ],
        }
        ```
        """
        let plan = try planner.decodePlan(from: raw)
        XCTAssertEqual(plan.schemaVersion, "1")
        XCTAssertEqual(plan.summary, "Update invoice\ntotal")
        XCTAssertEqual(plan.warnings, ["Check stamp manually"])
        let op = try XCTUnwrap(plan.operations.first)
        XCTAssertEqual(op.id, "1")
        XCTAssertNil(op.page)
        XCTAssertEqual(op.pages, .string("all"))
        XCTAssertEqual(op.targetText, "100")
        XCTAssertEqual(op.replacementText, "250.5")
        XCTAssertEqual(op.align, 2)
        XCTAssertEqual(op.bbox, [10, 20, 110, 40])
        XCTAssertEqual(op.unknownKeys, [])
    }

    func testDecodePlanFoldsPageSpecVariantsAndSupportsRecalculateTotalsFields() throws {
        let planner = AIPlanner(client: OMLXClient(config: AIConfig(), session: mockSession()))
        let raw = """
        {
          "summary": "Replace and recalc",
          "operations": [
            {"id": "op-1", "type": "replace_text", "page": "1", "target_text": "A", "replacement_text": "B"},
            {"id": "op-2", "type": "replace_text", "page": "1-2", "target_text": "C", "replacement_text": "D"},
            {"id": "op-3", "type": "replace_text", "page": [1, 2], "target_text": "E", "replacement_text": "F"},
            {"id": "op-4", "type": "recalculate_totals", "lines": [{"qty": 2, "rate": 50}], "tax_mode": "exclusive", "expected_total": 118}
          ]
        }
        """
        let plan = try planner.decodePlan(from: raw)
        XCTAssertEqual(plan.operations[0].page, 1)
        XCTAssertNil(plan.operations[0].pages)
        XCTAssertEqual(plan.operations[1].pages, .string("1-2"))
        XCTAssertEqual(plan.operations[2].pages, .list([1, 2]))
        XCTAssertEqual(plan.operations[3].taxMode, "exclusive")
        XCTAssertEqual(plan.operations[3].lines?.count, 1)
        XCTAssertEqual(plan.operations[3].expectedTotal, .int(118))
        XCTAssertEqual(plan.operations[3].unknownKeys, [])
    }

    func testDecodePlanUnwrapsEnvelopesAndReportsLengthTruncation() throws {
        let planner = AIPlanner(client: OMLXClient(config: AIConfig(), session: mockSession()))

        let wrapped = #"{"modification_plan":{"summary":"Wrapped","operations":[{"id":"op-1","type":"rotate_pages","pages":"1","angle":"90"}]}}"#
        let wrappedPlan = try planner.decodePlan(from: wrapped)
        XCTAssertEqual(wrappedPlan.operations.first?.angle, 90)

        let bareArray = #"[{"id":"op-1","type":"remove_text","pages":["1","2"],"target_text":"DRAFT"}]"#
        let arrayPlan = try planner.decodePlan(from: bareArray)
        XCTAssertEqual(arrayPlan.operations.first?.pages, .list([1, 2]))

        let singleOp = #"{"id":"op-1","type":"remove_text","pages":1,"target_text":"DRAFT"}"#
        let singlePlan = try planner.decodePlan(from: singleOp)
        XCTAssertEqual(singlePlan.operations.count, 1)

        do {
            _ = try planner.decodePlan(from: #"{"summary":"Cut off","operations":[{"id":"op-1""#, finishReason: "length")
            XCTFail("Expected invalid_plan failure")
        } catch let failure as EngineFailure {
            XCTAssertEqual(failure.code, "invalid_plan")
            XCTAssertTrue(failure.details?.contains("max_tokens") == true)
        }
    }

    func testGeneratePlanRetriesWithPrunedSchemaOnDecodeFailure() async throws {
        var config = AIConfig()
        config.baseURLString = "http://127.0.0.1:8000/v1"
        config.reasoningModel = "demo-model"

        var hadResponseFormat: [Bool] = []
        MockURLProtocol.handler = { request in
            let body = (try? JSONSerialization.jsonObject(with: Self.readRequestBody(request)) as? [String: Any]) ?? [:]
            XCTAssertNil(body["temperature"])
            XCTAssertNil(body["max_tokens"])
            XCTAssertNil(body["chat_template_kwargs"])
            hadResponseFormat.append(body["response_format"] != nil)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            let content = hadResponseFormat.count == 1
                ? "not json at all"
                : #"{"summary":"Removed","operations":[{"id":"op-1","type":"remove_text","pages":1,"target_text":"DRAFT"}]}"#
            let payload = try JSONSerialization.data(withJSONObject: [
                "model": "demo-model",
                "choices": [["message": ["content": content], "finish_reason": "stop"]]
            ])
            return (response, payload)
        }

        let client = OMLXClient(config: config, localOnly: true, session: mockSession())
        let planner = AIPlanner(client: client)
        let outcome = try await planner.generatePlan(
            instruction: #"Remove "DRAFT" on page 1"#,
            document: sampleDocument(),
            ocr: [:],
            ocrAvailable: true,
            enableAgentLoop: false
        )
        XCTAssertEqual(hadResponseFormat, [false, true])
        XCTAssertEqual(outcome.attempts, 2)
        XCTAssertEqual(outcome.plan.operations.first?.targetText, "DRAFT")
    }

    func testOMLXClientSalvagesReasoningFieldWithBracesInStrings() async throws {
        let tricky = #"Thinking: note {"brace":"}inside{"} done."#
        XCTAssertEqual(OMLXClient.lastJSONObject(in: tricky), #"{"brace":"}inside{"}"#)

        var config = AIConfig()
        config.baseURLString = "http://127.0.0.1:8000/v1"
        config.reasoningModel = "demo-model"

        MockURLProtocol.handler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            let payload = try JSONSerialization.data(withJSONObject: [
                "model": "demo-model",
                "choices": [[
                    "message": [
                        "content": "",
                        "reasoning": #"Plan is {"summary":"OK","operations":[{"id":"op-1","type":"remove_text","pages":1,"target_text":"}DRAFT{"}]}"#
                    ],
                    "finish_reason": "stop"
                ]]
            ])
            return (response, payload)
        }

        let client = OMLXClient(config: config, localOnly: true, session: mockSession())
        let result = try await client.chat(messages: [.user("plan")])
        XCTAssertEqual(result.finishReason, "stop")
        XCTAssertTrue(result.content.contains("}DRAFT{"))
    }

    private func sampleOCRPage(page: Int = 1, confidence: Double = 0.96, engine: String = "vision") -> OCRPageResult {
        let words = [
            OCRWord(text: "R9700", rect: CGRect(x: 40, y: 120, width: 50, height: 14), confidence: confidence),
            OCRWord(text: "1,19,", rect: CGRect(x: 400, y: 120, width: 32, height: 14), confidence: confidence),
            OCRWord(text: "915.25", rect: CGRect(x: 432, y: 120, width: 44, height: 14), confidence: confidence)
        ]
        let line = OCRLine(
            text: "R9700 1,19,915.25",
            rect: CGRect(x: 40, y: 120, width: 436, height: 14),
            confidence: confidence,
            words: words
        )
        return OCRPageResult(
            page: page,
            lines: [line],
            imageSize: CGSize(width: 595, height: 842),
            duration: 0.4,
            engine: engine
        )
    }

    func testPlanDecodesOptionalLimitationsAndNotesAndCatalogEnablesScannedReplace() throws {
        let planner = AIPlanner(client: OMLXClient(config: AIConfig(), session: mockSession()))
        let raw = """
        {
          "summary": "Edit scanned invoice",
          "limitations": "Raster background color is approximated.",
          "notes": ["Crucial SSD kept unchanged", "CGST and SGST at 9%"],
          "operations": [{"id": "op-1", "type": "replace_text", "page": 1, "target_text": "1,19,915.25", "replacement_text": "1,30,915.25"}]
        }
        """
        let plan = try planner.decodePlan(from: raw)
        XCTAssertEqual(plan.limitations, ["Raster background color is approximated."])
        XCTAssertEqual(plan.notes, ["Crucial SSD kept unchanged", "CGST and SGST at 9%"])

        let minimal = try planner.decodePlan(from: #"{"summary":"Min","operations":[{"id":"op-1","type":"compress"}]}"#)
        XCTAssertEqual(minimal.limitations, [])
        XCTAssertEqual(minimal.notes, [])

        let schema = OperationCatalog.planJSONSchema()
        let props = try XCTUnwrap(schema["properties"] as? [String: Any])
        XCTAssertNotNil(props["limitations"])
        XCTAssertNotNil(props["notes"])

        let replaceDef = try XCTUnwrap(OperationCatalog.definition(for: "replace_text"))
        XCTAssertFalse(replaceDef.requiresTextLayer)
        XCTAssertTrue(replaceDef.supportedPDFTypes.contains("scanned"))
    }

    func testTargetSummaryAndPageSpecEditingHelpers() {
        let types = [
            "add_searchable_text", "run_ocr", "recalculate_totals", "generate_corrected_draft",
            "rotate_pages", "crop_pages", "add_page_numbers", "compress", "extract_text", "extract_tables"
        ]
        for opType in types {
            let op = PlanOperation(id: "id-\(opType)", type: opType)
            XCTAssertFalse(op.targetSummary.isEmpty)
            XCTAssertFalse(op.targetSummary.contains(opType), "Unexpected raw type in targetSummary for \(opType): \(op.targetSummary)")
        }

        XCTAssertNil(PageSpec.fromUserInput("   "))
        XCTAssertEqual(PageSpec.fromUserInput("1"), .single(1))
        XCTAssertEqual(PageSpec.fromUserInput("all"), .string("all"))
        XCTAssertEqual(PageSpec.fromUserInput("1-3"), .string("1-3"))
        XCTAssertEqual(PageSpec.single(2).editableText, "2")
        XCTAssertFalse(PageSpec.list([1, 3]).editableText.isEmpty)
    }

    func testNormalizeDeduplicatesIdempotentOperationsOnly() {
        let s1 = PlanOperation(id: "op-1", type: "add_searchable_text")
        var s2 = PlanOperation(id: "op-2", type: "add_searchable_text")
        s2.language = "eng"
        var ocr1 = PlanOperation(id: "op-3", type: "run_ocr")
        ocr1.pages = .single(1)
        ocr1.dpi = 300
        var ocr2 = PlanOperation(id: "op-4", type: "run_ocr")
        ocr2.pages = .single(1)
        ocr2.language = "eng"
        var ocrDistinct = PlanOperation(id: "op-5", type: "run_ocr")
        ocrDistinct.pages = .single(2)
        ocrDistinct.dpi = 150
        var rep1 = PlanOperation(id: "op-6", type: "replace_text")
        rep1.page = 1
        rep1.targetText = "A"
        rep1.replacementText = "B"
        var rep2 = rep1
        rep2.id = "op-7"

        let normalized = AIPlanner.normalize(ModificationPlan(
            summary: "Dedup",
            operations: [s1, s2, ocr1, ocr2, ocrDistinct, rep1, rep2]
        ))
        XCTAssertEqual(normalized.operations.map(\.id), ["op-1", "op-3", "op-5", "op-6", "op-7"])
    }

    func testValidatorScannedReplaceRedundantOCRAndDeterministicCalcDetection() {
        let scannedDoc = sampleDocument(pageCount: 1, scannedPages: [1], texts: [:])

        var replaceOp = PlanOperation(id: "op-1", type: "replace_text")
        replaceOp.page = 1
        replaceOp.targetText = "1,19,915.25"
        replaceOp.replacementText = "1,30,915.25"
        let replacePlan = ModificationPlan(summary: "Update price", operations: [replaceOp])

        let withOCR = ModificationPlanValidator.validate(replacePlan, document: scannedDoc, ocrAvailable: true, ocr: [1: sampleOCRPage()])
        XCTAssertFalse(withOCR.contains { $0.severity == .error })
        XCTAssertTrue(withOCR.contains { $0.severity == .info })

        let withoutOCR = ModificationPlanValidator.validate(replacePlan, document: scannedDoc, ocrAvailable: false, ocr: [:])
        XCTAssertFalse(withoutOCR.contains { $0.severity == .error })
        XCTAssertTrue(withoutOCR.contains { $0.severity == .warning })

        var ocrOp = PlanOperation(id: "op-2", type: "run_ocr")
        ocrOp.pages = .single(1)
        let ocrPlan = ModificationPlan(summary: "OCR", operations: [ocrOp])
        let highConf = ModificationPlanValidator.validate(ocrPlan, document: scannedDoc, ocrAvailable: true, ocr: [1: sampleOCRPage(confidence: 0.95)])
        XCTAssertTrue(highConf.contains { $0.severity == .warning })
        let lowConf = ModificationPlanValidator.validate(ocrPlan, document: scannedDoc, ocrAvailable: true, ocr: [1: sampleOCRPage(confidence: 0.55)])
        XCTAssertFalse(lowConf.contains { $0.severity == .warning })

        XCTAssertTrue(ModificationPlanValidator.missingDeterministicCalculation(
            plan: replacePlan,
            instruction: "Change R9700 price to 1,30,915.25, recalculate both GST at 9% and update the grand total"
        ))
        var recalcOp = PlanOperation(id: "op-3", type: "recalculate_totals")
        recalcOp.taxMode = "cgst_sgst"
        XCTAssertFalse(ModificationPlanValidator.missingDeterministicCalculation(
            plan: ModificationPlan(summary: "With recalc", operations: [replaceOp, recalcOp]),
            instruction: "Recalculate both GST at 9% and update the grand total"
        ))
        XCTAssertFalse(ModificationPlanValidator.missingDeterministicCalculation(
            plan: replacePlan,
            instruction: #"Replace "Total: 100" with "Total: 200""#
        ))
        var wm = PlanOperation(id: "op-4", type: "add_watermark")
        wm.text = "GST INVOICE"
        XCTAssertFalse(ModificationPlanValidator.missingDeterministicCalculation(
            plan: ModificationPlan(summary: "Watermark", operations: [wm]),
            instruction: "Add a GST invoice watermark"
        ))
    }

    func testGeneratePlanOneShotRetryForMissingRecalculateTotals() async throws {
        var config = AIConfig()
        config.baseURLString = "http://127.0.0.1:8000/v1"
        config.reasoningModel = "demo-model"
        let scannedDoc = sampleDocument(pageCount: 1, scannedPages: [1], texts: [:])
        let prompt = "Change R9700 price to 1,30,915.25 and recalculate CGST, SGST and final total"

        var attempt = 0
        MockURLProtocol.handler = { req in
            attempt += 1
            let content = attempt == 1
                ? #"{"summary":"Initial","operations":[{"id":"op-1","type":"replace_text","page":1,"target_text":"1,19,915.25","replacement_text":"1,30,915.25"}]}"#
                : #"{"summary":"Repaired","operations":[{"id":"op-1","type":"recalculate_totals","calculation":{"tax_mode":"cgst_sgst","currency":"INR","items":[{"description":"R9700","quantity":1,"unit_price":130915.25,"tax_rate":18}]}},{"id":"op-2","type":"replace_text","page":1,"target_text":"1,19,915.25","replacement_text":"1,30,915.25"}]}"#
            let payload = try JSONSerialization.data(withJSONObject: [
                "model": "demo-model",
                "choices": [["message": ["content": content], "finish_reason": "stop"]]
            ])
            return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, payload)
        }
        let repaired = try await AIPlanner(client: OMLXClient(config: config, localOnly: true, session: mockSession()))
            .generatePlan(instruction: prompt, document: scannedDoc, ocr: [1: sampleOCRPage()], ocrAvailable: true, enableAgentLoop: false)
        XCTAssertEqual(attempt, 2)
        XCTAssertEqual(repaired.plan.summary, "Repaired")
        XCTAssertTrue(repaired.plan.operations.contains { $0.type == "recalculate_totals" })

        var fallbackAttempt = 0
        MockURLProtocol.handler = { req in
            fallbackAttempt += 1
            let content = #"{"summary":"StillNoRecalc-\#(fallbackAttempt)","operations":[{"id":"op-1","type":"replace_text","page":1,"target_text":"1,19,915.25","replacement_text":"1,30,915.25"}]}"#
            let payload = try JSONSerialization.data(withJSONObject: [
                "model": "demo-model",
                "choices": [["message": ["content": content], "finish_reason": "stop"]]
            ])
            return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, payload)
        }
        let keptInitial = try await AIPlanner(client: OMLXClient(config: config, localOnly: true, session: mockSession()))
            .generatePlan(instruction: prompt, document: scannedDoc, ocr: [1: sampleOCRPage()], ocrAvailable: true, enableAgentLoop: false)
        XCTAssertEqual(fallbackAttempt, 2)
        XCTAssertEqual(keptInitial.plan.summary, "StillNoRecalc-1")
        XCTAssertTrue(keptInitial.issues.contains { $0.severity == .warning })
    }

    func testOCRSidecarEncodingAndPlanHighlightResolver() throws {
        let ocr = [1: sampleOCRPage()]
        let data = try WorkspaceManager.encodeOCRSidecarData(ocr)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let pages = try XCTUnwrap(json["pages"] as? [String: Any])
        let page1 = try XCTUnwrap(pages["1"] as? [String: Any])
        XCTAssertEqual(page1["engine"] as? String, "vision")
        XCTAssertEqual((page1["lines"] as? [[String: Any]])?.count, 1)
        XCTAssertNotNil(page1["average_confidence"])

        var priceOp = PlanOperation(id: "op-price", type: "replace_text")
        priceOp.page = 1
        priceOp.targetText = "1,19,915.25"
        priceOp.replacementText = "1,30,915.25"

        var boxOp = PlanOperation(id: "op-box", type: "redact_region")
        boxOp.pages = .single(1)
        boxOp.bbox = [10, 20, 110, 50]

        var disabledOp = PlanOperation(id: "op-off", type: "remove_text")
        disabledOp.pages = .single(1)
        disabledOp.targetText = "R9700"

        let plan = ModificationPlan(summary: "Highlights", operations: [priceOp, boxOp, disabledOp])
        let highlights = PlanHighlightResolver.resolve(
            plan: plan,
            enabledIDs: ["op-price", "op-box"],
            pageCount: 1,
            ocr: ocr
        )
        XCTAssertEqual(highlights.count, 2)
        let priceHit = try XCTUnwrap(highlights.first { $0.operationID == "op-price" })
        XCTAssertEqual(priceHit.rect.minX, 400, accuracy: 0.5)
        XCTAssertEqual(priceHit.rect.width, 76, accuracy: 0.5)
        XCTAssertEqual(priceHit.kind, .edit)
        XCTAssertTrue(priceHit.isTopLeftSpace)

        let boxHit = try XCTUnwrap(highlights.first { $0.operationID == "op-box" })
        XCTAssertEqual(boxHit.rect, CGRect(x: 10, y: 20, width: 100, height: 30))
        XCTAssertEqual(boxHit.kind, .destructive)
    }

    private static func readRequestBody(_ request: URLRequest) -> Data {
        if let direct = request.httpBody { return direct }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var collected = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            collected.append(buffer, count: count)
        }
        return collected
    }

    func testOMLXClientParsesNativeAndEmbeddedToolCallsAndMapsUnsupported() async throws {
        var config = AIConfig()
        config.baseURLString = "http://127.0.0.1:8000/v1"
        config.reasoningModel = "demo-model"

        MockURLProtocol.handler = { req in
            let payload = try JSONSerialization.data(withJSONObject: [
                "model": "demo-model",
                "choices": [[
                    "message": [
                        "content": NSNull(),
                        "tool_calls": [
                            ["id": "tc-1", "type": "function", "function": ["name": "read_page", "arguments": "{\"page\":1}"]],
                            ["id": "tc-2", "type": "function", "function": ["name": "search_document", "arguments": ["query": "1,250.00"]]]
                        ]
                    ],
                    "finish_reason": "tool_calls"
                ]]
            ])
            return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, payload)
        }
        let nativeResult = try await OMLXClient(config: config, localOnly: true, session: mockSession()).chat(
            messages: [.user("inspect")],
            tools: OperationCatalog.agentToolSchemas(includeVision: false, includeCalculation: false),
            disableThinking: false
        )
        XCTAssertEqual(nativeResult.toolCalls.count, 2)
        XCTAssertEqual(nativeResult.toolCalls[0].name, "read_page")
        XCTAssertEqual(nativeResult.toolCalls[0].parsedArguments()?["page"] as? Int, 1)
        XCTAssertEqual(nativeResult.toolCalls[1].name, "search_document")
        XCTAssertEqual(nativeResult.toolCalls[1].parsedArguments()?["query"] as? String, "1,250.00")

        let embedded = OMLXClient.extractEmbeddedToolCalls(from: """
            Thinking first.
            <tool_call>{"name":"read_page","arguments":{"page":2,"include_coords":true}}</tool_call>
            """)
        XCTAssertEqual(embedded.count, 1)
        XCTAssertEqual(embedded.first?.name, "read_page")
        XCTAssertEqual(embedded.first?.parsedArguments()?["page"] as? Int, 2)

        MockURLProtocol.handler = { req in
            let payload = Data(#"{"error":{"message":"tools not supported for this model"}}"#.utf8)
            return (HTTPURLResponse(url: req.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!, payload)
        }
        do {
            _ = try await OMLXClient(config: config, localOnly: true, session: mockSession()).chat(
                messages: [.user("inspect")],
                tools: OperationCatalog.agentToolSchemas(includeVision: false, includeCalculation: false),
                disableThinking: false
            )
            XCTFail("Expected tools_unsupported error")
        } catch let failure as EngineFailure {
            XCTAssertEqual(failure.code, "tools_unsupported")
        }
    }

    func testAgentLoopSearchesCalculatesValidatesAndSubmitsBBoxScopedPlan() async throws {
        var config = AIConfig()
        config.baseURLString = "http://127.0.0.1:8000/v1"
        config.reasoningModel = "demo-model"

        let scannedDoc = sampleDocument(pageCount: 1, scannedPages: [1], texts: [:])
        let ocrPage = OCRPageResult(
            page: 1,
            lines: [
                OCRLine(text: "Item A", rect: CGRect(x: 40, y: 120, width: 60, height: 14), confidence: 0.98,
                        words: [OCRWord(text: "Item A", rect: CGRect(x: 40, y: 120, width: 60, height: 14), confidence: 0.98)]),
                OCRLine(text: "1,250.00", rect: CGRect(x: 360, y: 120, width: 60, height: 14), confidence: 0.98,
                        words: [OCRWord(text: "1,250.00", rect: CGRect(x: 360, y: 120, width: 60, height: 14), confidence: 0.98)]),
                OCRLine(text: "1,250.00", rect: CGRect(x: 480, y: 120, width: 60, height: 14), confidence: 0.98,
                        words: [OCRWord(text: "1,250.00", rect: CGRect(x: 480, y: 120, width: 60, height: 14), confidence: 0.98)])
            ],
            imageSize: CGSize(width: 595, height: 842),
            duration: 0.2,
            engine: "vision"
        )

        var step = 0
        var sawTwoMatches = false
        var sawCalcOutput = false
        var sawRejection = false
        MockURLProtocol.handler = { req in
            step += 1
            let body = (try? JSONSerialization.jsonObject(with: Self.readRequestBody(req)) as? [String: Any]) ?? [:]
            XCTAssertNotNil(body["tools"])
            XCTAssertNil(body["response_format"])
            XCTAssertNil(body["chat_template_kwargs"])
            let messages = (body["messages"] as? [[String: Any]]) ?? []
            let lastToolContent = messages.last { ($0["role"] as? String) == "tool" }?["content"] as? String
            let lastToolJSON = lastToolContent
                .flatMap { $0.data(using: .utf8) }
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }

            let toolCall: [String: Any]
            switch step {
            case 1:
                toolCall = ["id": "c1", "type": "function", "function": ["name": "search_document", "arguments": #"{"query":"1,250.00","page":1}"#]]
            case 2:
                let matches = (lastToolJSON?["matches"] as? [[String: Any]]) ?? []
                let firstBox = matches.first?["bbox"] as? [Double]
                let secondBox = matches.last?["bbox"] as? [Double]
                sawTwoMatches = (lastToolJSON?["count"] as? Int) == 2 && matches.count == 2 && firstBox != secondBox && (matches.first?["row"] as? String) == "P1-R01"
                toolCall = ["id": "c2", "type": "function", "function": ["name": "calculate_totals", "arguments": #"{"tax_mode":"cgst_sgst","currency":"INR","items":[{"description":"Item A","quantity":1,"unit_price":1500,"tax_rate":18}]}"#]]
            case 3:
                sawCalcOutput = lastToolContent?.contains("1,770.00") == true
                toolCall = ["id": "c3", "type": "function", "function": ["name": "submit_plan", "arguments": #"{"summary":"Missing target","operations":[{"id":"op-1","type":"replace_text","page":1,"replacement_text":"1,500.00"}]}"#]]
            default:
                sawRejection = (lastToolJSON?["accepted"] as? Bool) == false && !((lastToolJSON?["errors"] as? [String]) ?? []).isEmpty
                toolCall = ["id": "c4", "type": "function", "function": ["name": "submit_plan", "arguments": #"{"summary":"Updated Item A rate","operations":[{"id":"op-1","type":"replace_text","page":1,"target_text":"1,250.00","replacement_text":"1,500.00","bbox":[360,120,420,134],"align":2}]}"#]]
            }

            let payload = try JSONSerialization.data(withJSONObject: [
                "model": "demo-model",
                "choices": [["message": ["content": "", "tool_calls": [toolCall]], "finish_reason": "tool_calls"]]
            ])
            return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, payload)
        }

        let planner = AIPlanner(client: OMLXClient(config: config, localOnly: true, session: mockSession())) { _ in
            .object([
                "subtotal_formatted": .string("1,500.00"),
                "tax_total_formatted": .string("270.00"),
                "grand_total_formatted": .string("1,770.00")
            ])
        }
        let outcome = try await planner.generatePlan(
            instruction: "Change Item A rate from 1,250.00 to 1,500.00 and recalculate GST total",
            document: scannedDoc,
            ocr: [1: ocrPage],
            ocrAvailable: true
        )
        XCTAssertTrue(sawTwoMatches)
        XCTAssertTrue(sawCalcOutput)
        XCTAssertTrue(sawRejection)
        XCTAssertTrue(outcome.usedAgentLoop)
        XCTAssertTrue(outcome.usedDeterministicCalculation)
        XCTAssertEqual(outcome.toolSteps, 4)
        XCTAssertEqual(outcome.issues.filter { $0.severity == .error }.count, 0)
        XCTAssertFalse(outcome.issues.contains { $0.message.localizedCaseInsensitiveContains("recalculate_totals") })
        XCTAssertEqual(outcome.plan.operations.first?.bbox, [360, 120, 420, 134])
    }

    func testAgentLoopFallsBackToPlainJSONSingleShotWhenToolsUnsupported() async throws {
        var config = AIConfig()
        config.baseURLString = "http://127.0.0.1:8000/v1"
        config.reasoningModel = "demo-model"

        var callCount = 0
        var fallbackUsedPlainJSONAndThinking = false
        MockURLProtocol.handler = { req in
            callCount += 1
            let body = (try? JSONSerialization.jsonObject(with: Self.readRequestBody(req)) as? [String: Any]) ?? [:]
            if callCount == 1 {
                let err = Data(#"{"error":{"message":"tools are not supported"}}"#.utf8)
                return (HTTPURLResponse(url: req.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!, err)
            }
            fallbackUsedPlainJSONAndThinking = body["tools"] == nil && body["response_format"] == nil && body["chat_template_kwargs"] == nil
            let payload = try JSONSerialization.data(withJSONObject: [
                "model": "demo-model",
                "choices": [["message": ["content": #"{"summary":"Removed","operations":[{"id":"op-1","type":"remove_text","pages":1,"target_text":"DRAFT"}]}"#], "finish_reason": "stop"]]
            ])
            return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, payload)
        }

        let outcome = try await AIPlanner(client: OMLXClient(config: config, localOnly: true, session: mockSession())).generatePlan(
            instruction: #"Remove "DRAFT" on page 1"#,
            document: sampleDocument(),
            ocr: [:],
            ocrAvailable: true
        )
        XCTAssertEqual(callCount, 2)
        XCTAssertTrue(fallbackUsedPlainJSONAndThinking)
        XCTAssertFalse(outcome.usedAgentLoop)
        XCTAssertEqual(outcome.plan.operations.first?.targetText, "DRAFT")
    }

    func testCatalogPruningAndRowGroupedOCRContext() {
        let scannedDoc = sampleDocument(pageCount: 1, scannedPages: [1], texts: [:])
        let editTypes = Set(OperationCatalog.relevantDefinitions(for: scannedDoc, instruction: "Change price from 100 to 120").map(\.type))
        XCTAssertFalse(editTypes.contains("fill_form"))
        XCTAssertFalse(editTypes.contains("extract_text"))
        XCTAssertFalse(editTypes.contains("extract_tables"))
        XCTAssertFalse(editTypes.contains("generate_corrected_draft"))
        XCTAssertTrue(editTypes.contains("replace_text"))

        let draftTypes = Set(OperationCatalog.relevantDefinitions(for: scannedDoc, instruction: "Create an unsigned revision draft PDF").map(\.type))
        XCTAssertTrue(draftTypes.contains("generate_corrected_draft"))

        let replaceParams = Set((OperationCatalog.definitions.first { $0.type == "replace_text" }?.parameters ?? []).map(\.name))
        XCTAssertTrue(replaceParams.isSuperset(of: ["bbox", "align", "padding"]))

        let rows = PromptLibrary.groupOCRLinesIntoRows([
            OCRLine(text: "1,250.00", rect: CGRect(x: 480, y: 120, width: 60, height: 14), confidence: 0.98, words: []),
            OCRLine(text: "Item A", rect: CGRect(x: 40, y: 121, width: 60, height: 14), confidence: 0.98, words: []),
            OCRLine(text: "1,000.00", rect: CGRect(x: 360, y: 119, width: 60, height: 14), confidence: 0.98, words: [])
        ], page: 1)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].label, "P1-R01")
        XCTAssertEqual(rows[0].formatted(), "[P1-R01] Item A | 1,000.00 | 1,250.00")

        let longLines = (0..<120).map { idx in
            OCRLine(text: "Line \(idx) description segment value 12,345.67", rect: CGRect(x: 40, y: Double(idx * 16), width: 420, height: 12), confidence: 0.98, words: [])
        }
        let longOCR = OCRPageResult(page: 1, lines: longLines, imageSize: CGSize(width: 595, height: 2200), duration: 0.4, engine: "vision")
        let generous = PromptLibrary.documentContext(document: scannedDoc, ocr: [1: longOCR], characterBudget: 80_000)
        XCTAssertGreaterThan(generous.count, 3_200)
        XCTAssertTrue(generous.contains("Line 119"))

        let tight = PromptLibrary.documentContext(document: scannedDoc, ocr: [1: longOCR], characterBudget: 900)
        XCTAssertTrue(tight.contains("read_page"))
    }

    func testValidatorBlocksCollidingReplacementsWithoutBBoxAndFuzzySearchFindsGarbledOCR() throws {
        let doc = sampleDocument(pageCount: 1, scannedPages: [1], texts: [:])
        let ocrPage = OCRPageResult(
            page: 1,
            lines: [
                OCRLine(
                    text: "85044090 13,135.59",
                    rect: CGRect(x: 40, y: 200, width: 320, height: 12),
                    confidence: 0.95,
                    words: [
                        OCRWord(text: "85044090", rect: CGRect(x: 40, y: 200, width: 60, height: 12), confidence: 0.95),
                        OCRWord(text: "13,135.59", rect: CGRect(x: 300, y: 200, width: 60, height: 12), confidence: 0.95),
                    ]
                ),
                OCRLine(
                    text: "84733099 13,135.59",
                    rect: CGRect(x: 40, y: 230, width: 320, height: 12),
                    confidence: 0.95,
                    words: [
                        OCRWord(text: "84733099", rect: CGRect(x: 40, y: 230, width: 60, height: 12), confidence: 0.95),
                        OCRWord(text: "13,135.59", rect: CGRect(x: 300, y: 230, width: 60, height: 12), confidence: 0.95),
                    ]
                ),
                OCRLine(
                    text: "Tax 1,182,20",
                    rect: CGRect(x: 40, y: 260, width: 200, height: 12),
                    confidence: 0.88,
                    words: [
                        OCRWord(text: "Tax", rect: CGRect(x: 40, y: 260, width: 30, height: 12), confidence: 0.9),
                        OCRWord(text: "1,182,20", rect: CGRect(x: 180, y: 260, width: 60, height: 12), confidence: 0.85),
                    ]
                ),
            ],
            imageSize: CGSize(width: 595, height: 842),
            duration: 0.2,
            engine: "vision"
        )

        var op1 = PlanOperation(id: "op-1", type: "replace_text")
        op1.page = 1
        op1.targetText = "13,135.59"
        op1.replacementText = "15,135.59"

        var op2 = PlanOperation(id: "op-2", type: "replace_text")
        op2.page = 1
        op2.targetText = "13,135.59"
        op2.replacementText = "16,143.89"

        let collidingPlan = ModificationPlan(
            summary: "Update two items",
            operations: [op1, op2]
        )
        let collidingIssues = ModificationPlanValidator.validate(
            collidingPlan,
            document: doc,
            ocrAvailable: true,
            ocr: [1: ocrPage]
        )
        XCTAssertTrue(collidingIssues.contains { $0.severity == .error && $0.message.contains("bbox is required") })

        op1.bbox = [300, 200, 360, 212]
        op2.bbox = [300, 230, 360, 242]
        let disambiguatedPlan = ModificationPlan(
            summary: "Update two items with bboxes",
            operations: [op1, op2]
        )
        let cleanIssues = ModificationPlanValidator.validate(
            disambiguatedPlan,
            document: doc,
            ocrAvailable: true,
            ocr: [1: ocrPage]
        )
        XCTAssertFalse(cleanIssues.contains { $0.severity == .error })
        XCTAssertFalse(cleanIssues.contains { $0.message.contains("matched 2 occurrences") })

        let searchPayload = AIPlanner.executeSearchTool(
            query: "1,182.20",
            pageSpec: .single(1),
            mode: "exact",
            document: doc,
            ocr: [1: ocrPage],
            pdfDocument: nil
        )
        XCTAssertTrue(searchPayload.contains("ocr_fuzzy"))
        XCTAssertTrue(searchPayload.contains("1,182,20"))
    }

    func testCoreTextTypographyMetricsCurrencyFallbackAndLayoutFit() {
        for weight in TextStyle.Weight.allCases {
            let style = TextStyle(name: "w-\(weight.rawValue)", weight: weight, fontSize: 10.0, lineHeight: 13.5)
            let metrics = TypographyService.metrics(for: style)
            XCTAssertGreaterThan(metrics.ascender, 0)
            XCTAssertGreaterThan(metrics.naturalLineHeight, 10.0)
            let width = TypographyService.measureWidth("₹1,30,915.25", style: style)
            XCTAssertGreaterThan(width, 20.0)
        }

        let narrowCell = LayoutContainer(
            id: "cell-1",
            kind: "table_cell",
            page: 1,
            bounds: [100, 100, 145, 115],
            padding: LayoutPadding(top: 1.5, right: 2.0, bottom: 1.5, left: 2.0),
            styleName: "table_numeric",
            singleLine: true,
            clipSafe: true
        )
        let okFit = TypographyService.evaluateFit("700.00", in: narrowCell, style: .tableNumeric, singleLine: true)
        XCTAssertTrue(okFit.fits)
        XCTAssertTrue(okFit.missingGlyphCharacters.isEmpty)

        let overflowFit = TypographyService.evaluateFit(
            "123,456,789,012.99 EXTRA",
            in: narrowCell,
            style: .tableNumeric,
            singleLine: true
        )
        XCTAssertFalse(overflowFit.fits)
        XCTAssertNotNil(overflowFit.reason)
    }

    func testSignedDocumentAndVisualMarkWarningsAndFontSizeValidation() {
        let signedDoc = sampleDocument(pageCount: 1, signed: true)
        var replaceOp = PlanOperation(id: "op-1", type: "replace_text")
        replaceOp.page = 1
        replaceOp.targetText = "100.00"
        replaceOp.replacementText = "200.00"

        let signedIssues = ModificationPlanValidator.validate(
            ModificationPlan(summary: "Edit signed", operations: [replaceOp]),
            document: signedDoc,
            ocrAvailable: true
        )
        XCTAssertTrue(signedIssues.contains { $0.severity == .warning && $0.message.contains("digital signature") })

        var docWithMarks = sampleDocument(pageCount: 1, signed: false)
        let mark = ProtectedRegion(
            id: "vmark-1",
            page: 1,
            kind: "visual_signature",
            bounds: [60, 700, 180, 760],
            reason: "Authorised Signatory",
            immutable: true
        )
        docWithMarks = PDFDocumentInfo(
            path: docWithMarks.path,
            fileSize: docWithMarks.fileSize,
            sha256: docWithMarks.sha256,
            pdfVersion: docWithMarks.pdfVersion,
            pageCount: docWithMarks.pageCount,
            pageSizeMixed: docWithMarks.pageSizeMixed,
            documentClassification: docWithMarks.documentClassification,
            hasTextLayer: docWithMarks.hasTextLayer,
            hasImages: docWithMarks.hasImages,
            totalTextLength: docWithMarks.totalTextLength,
            pages: docWithMarks.pages,
            fonts: docWithMarks.fonts,
            formFields: docWithMarks.formFields,
            bookmarks: docWithMarks.bookmarks,
            metadata: docWithMarks.metadata,
            permissions: docWithMarks.permissions,
            signatures: PDFSignatureInfo(
                hasSignatureFields: false,
                signed: false,
                fieldNames: [],
                detail: nil,
                visualMarks: [mark]
            ),
            encrypted: false,
            pageTexts: docWithMarks.pageTexts,
            secondaryVerification: nil,
            protectedRegions: [mark]
        )
        let markIssues = ModificationPlanValidator.validate(
            ModificationPlan(summary: "Edit stamped", operations: [replaceOp]),
            document: docWithMarks,
            ocrAvailable: true
        )
        XCTAssertTrue(markIssues.contains { $0.severity == .warning && $0.message.contains("Visual authorization marks") })

        replaceOp.fontSize = -4.0
        let badFontSizeIssues = ModificationPlanValidator.validate(
            ModificationPlan(summary: "Bad font", operations: [replaceOp]),
            document: sampleDocument(),
            ocrAvailable: true
        )
        XCTAssertTrue(badFontSizeIssues.contains { $0.severity == .error && $0.message.contains("font_size") })
    }

    func testCategorizedValidationReportDecodingAndExportBlocking() throws {
        let json = """
        {
          "status": "failed",
          "export_blocked": true,
          "page_count": 2,
          "passed_count": 4,
          "warning_count": 1,
          "failed_count": 1,
          "checks": [
            {"id": "qpdf", "name": "QPDF", "category": "structural", "severity": "info", "status": "pass", "detail": "ok", "affected_pages": []},
            {"id": "text_overflow", "name": "Text fits permitted containers", "category": "layout", "severity": "critical", "status": "fail", "detail": "Overflowed cell", "affected_pages": [1]},
            {"id": "signature_invalidation", "name": "Signature check", "category": "integrity", "severity": "warning", "status": "warn", "detail": "Signed source invalidated", "affected_pages": [1, 2]}
          ],
          "categories": {
            "layout": {"status": "failed", "passed_count": 0, "warning_count": 0, "failed_count": 1, "critical_count": 1, "affected_pages": [1]}
          }
        }
        """
        let report = try JSONDecoder().decode(ValidationReport.self, from: Data(json.utf8))
        XCTAssertTrue(report.failed)
        XCTAssertFalse(report.passed)
        XCTAssertEqual(report.exportBlocked, true)
        XCTAssertEqual(report.checks(in: .layout).count, 1)
        XCTAssertEqual(report.checks(in: .layout).first?.affectedPagesLabel, "Page 1")
        XCTAssertEqual(report.checks(in: .integrity).first?.affectedPagesLabel, "Pages 1, 2")
        XCTAssertEqual(report.categories?["layout"]?.criticalCount, 1)
    }

    func testPythonEnvironmentPrependsVenvBinToPath() {
        let env = PythonBridge.pythonEnvironment(for: "/Users/test/Library/Application Support/AairaPDFStudio/python-env/bin/python")
        let path = env["PATH"] ?? ""
        XCTAssertTrue(path.hasPrefix("/Users/test/Library/Application Support/AairaPDFStudio/python-env/bin:"))
        XCTAssertTrue(path.contains("/opt/homebrew/bin"))
        XCTAssertEqual(env["PYTHONIOENCODING"], "utf-8")
        XCTAssertEqual(env["PYTHONDONTWRITEBYTECODE"], "1")
    }

    func testVirtualEnvHealthCheckDetectsBrokenExecutable() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aaira-broken-venv-\(UUID().uuidString)", isDirectory: true)
        let binDir = tempDir.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let brokenPython = binDir.appendingPathComponent("python")
        try "#!/bin/sh\nexit 1\n".write(to: brokenPython, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: brokenPython.path)

        let healthy = await PythonBridge.isVirtualEnvHealthy(pythonExecutable: brokenPython.path)
        XCTAssertFalse(healthy)

        XCTAssertTrue(DependencyManager.isPythonSupported("Python 3.14.2"))
        XCTAssertTrue(DependencyManager.isPythonSupported("Python 3.15.3"))
        XCTAssertFalse(DependencyManager.isPythonSupported("Python 3.10.9"))
    }
}
