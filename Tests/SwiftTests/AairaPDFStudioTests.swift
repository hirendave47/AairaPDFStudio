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
        config.useStructuredOutput = false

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

    func testGeneratePlanRetriesWithoutResponseFormatOnDecodeFailure() async throws {
        var config = AIConfig()
        config.baseURLString = "http://127.0.0.1:8000/v1"
        config.reasoningModel = "demo-model"
        config.useStructuredOutput = true

        var hadResponseFormat: [Bool] = []
        MockURLProtocol.handler = { request in
            let bodyData: Data
            if let direct = request.httpBody {
                bodyData = direct
            } else if let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var collected = Data()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count <= 0 { break }
                    collected.append(buffer, count: count)
                }
                bodyData = collected
            } else {
                bodyData = Data()
            }
            let body = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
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
            ocrAvailable: true
        )
        XCTAssertEqual(hadResponseFormat, [true, false])
        XCTAssertEqual(outcome.attempts, 2)
        XCTAssertEqual(outcome.plan.operations.first?.targetText, "DRAFT")
    }

    func testOMLXClientSalvagesReasoningFieldWithBracesInStrings() async throws {
        let tricky = #"Thinking: note {"brace":"}inside{"} done."#
        XCTAssertEqual(OMLXClient.lastJSONObject(in: tricky), #"{"brace":"}inside{"}"#)

        var config = AIConfig()
        config.baseURLString = "http://127.0.0.1:8000/v1"
        config.reasoningModel = "demo-model"
        config.useStructuredOutput = false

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
}
