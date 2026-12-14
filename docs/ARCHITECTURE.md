# Architecture

Aaira PDF Studio separates three concerns that must never blur:

1. **Understanding** — the local LLM interprets an instruction against the
   document and proposes operations.
2. **Execution** — a fixed Python operation registry performs edits.
3. **Verification** — structural and visual checks decide whether the result may
   be exported.

```
SwiftUI UI  ──►  AppState (orchestration)
                    │
                    ├─ PDFInspectionService ──► Python engine "inspect"
                    ├─ OCRService (Apple Vision) ──► bounding boxes + text
                    ├─ OMLXClient ──► POST /v1/chat/completions (JSON plan)
                    ├─ ModificationPlanValidator (pages, params, registry)
                    └─ PlanExecutionService ──► PythonBridge (JSON over stdio)
                                                    │
                                                    ├─ operations.py (registry)
                                                    ├─ validate_pdf.py (QPDF, pdfinfo, render, absent text)
                                                    └─ compare_pdf.py (pixel diff + previews)
```

## Modules

### Swift application

| File | Responsibility |
| --- | --- |
| `App/AairaPDFStudioApp.swift` | SwiftUI entry point, window, commands, `--headless` branch |
| `ViewModels/AppState.swift` | Single source of truth: import → inspect → OCR → plan → apply → export, undo, logging |
| `Services/OMLXClient.swift` | `GET /v1/models`, `POST /v1/chat/completions`, streaming; disables reasoning-mode thinking and recovers JSON from `reasoning_content` |
| `Services/AIPlanner.swift` | Builds prompt, calls the model, extracts JSON, decodes, validates, retries once with findings |
| `Services/PromptLibrary.swift` | Loads `Resources/Prompts/*.txt`, builds the bounded document context |
| `Services/ModificationPlanValidator.swift` | Rejects unknown operations, bad pages, invalid rectangles, unresolved targets; flags signatures and OCR ambiguity |
| `Services/PlanExecutionService.swift` | Sends the approved plan to the engine, decodes the report, runs the visual comparison |
| `Services/PythonBridge.swift` | JSON-over-stdio transport: one request, one response, absolute paths |
| `Services/ProcessRunner.swift` | Safe `Process` execution: argument arrays, PATH for Homebrew, timeout, cancellation, resume-once exit handling |
| `Services/PDFInspectionService.swift` | Wraps the `inspect` command |
| `Services/OCRService.swift` | Apple Vision `VNRecognizeTextRequest`, line grouping, confidence |
| `Services/PDFValidationService.swift` | Wraps `validate` |
| `Services/DependencyManager.swift` | Discovers tools, versions, venv and Python packages; powers Settings → Dependencies |
| `Services/WorkspaceManager.swift` | Per-job private directories, SHA-256 integrity, plan/report files, cleanup |
| `Models/*` | Codable models for documents, plans, operations, validation, comparison |

UI is three columns: `DocumentSidebar` (pages, metadata, history),
`PDFWorkspaceView`/`PDFViewer` (PDFKit via `NSViewRepresentable`, compare mode),
`AIEditorPanel` (instruction, plan review, progress, logs). Settings is a
separate scene.

### Configuration

`AIConfig` (in `Models/AIModel.swift`) holds base URL, model ids, temperature,
token limit, timeout, structured-output toggle. `SettingsStore` persists it in
`UserDefaults`; the API key, when present, lives in the Keychain. The URL is
validated against loopback/`.local` while `localOnlyNetworking` is on.

### Python engine (`Resources/Python`)

| File | Responsibility |
| --- | --- |
| `main.py` | stdio protocol and command dispatch: `doctor`, `catalog`, `inspect`, `extract_text`, `extract_tables`, `ocr`, `locate`, `execute`, `validate`, `compare`, `render`, `calc` |
| `common.py` | Tool discovery, `run_tool` (argv only), page-spec parsing, path sanitisation, SHA-256 |
| `inspect_pdf.py` | Page classification, boxes, fonts, images, forms, TOC, permissions, signatures |
| `ocr_engine.py` | Tesseract TSV → lines/words with PDF-point rectangles, native-then-OCR `locate_text` |
| `operations.py` | The operation registry. Each operation is an explicit function with a fixed parameter contract |
| `validate_pdf.py` | QPDF `--check`, `pdfinfo`, page count/size, absent/present text (native or OCR), rotations, render check |
| `compare_pdf.py` | Rasterised pixel diff, changed regions, preview overlays, page rendering |
| `calculations.py` | Decimal money math, Indian/international grouping, amount in words, taxes, round-off, reconciliation |

The engine has no network code. It accepts only absolute paths, refuses `/`, the
home directory and the source path as output, and never evaluates strings as
code.

## Request/response protocol

Request (stdin, one JSON object):

```json
{
  "command": "execute",
  "pdf": "/Users/me/Library/Application Support/AIPDFEditor/jobs/<uuid>/source.pdf",
  "output": "/Users/me/Library/Application Support/AIPDFEditor/jobs/<uuid>/modified.pdf",
  "args": {
    "operations": [{"type": "remove_text", "target_text": "DRAFT", "pages": "all"}],
    "job_dir": "/Users/me/Library/Application Support/AIPDFEditor/jobs/<uuid>",
    "ocr_language": "eng",
    "image_quality": 92
  },
  "requestID": "..."
}
```

Response (stdout, exactly one object; diagnostics go to stderr):

```json
{"ok": true, "command": "execute", "data": { ... }, "error": null, "duration_ms": 4210.5}
```

Exit codes: `0` success, `2` expected engine error (details in `error`),
`3` unexpected internal error.

## Planning contract

The model returns JSON such as:

```json
{
  "schema_version": "1.0",
  "summary": "Remove the draft stamp on all pages",
  "operations": [
    {"id": "operation-001", "type": "remove_text",
     "pages": "all", "target_text": "UNSIGNED CORRECTED DRAFT"}
  ],
  "warnings": [],
  "validation_required": true
}
```

Decoding tolerates code fences and prose. Validation runs before anything is
executed; a plan with blocking errors is sent back to the model exactly once with
the findings, and the repaired plan must not add new errors. Execution happens
only from the reviewed, validated plan.

## Scanned documents

For image-only pages, `locate_text` renders the page at 300 dpi, runs Tesseract,
matches lines case-insensitively with normalised whitespace, and converts the
pixel boxes back to PDF points. `remove_text` then applies a **true pixel
redaction** (`PDF_REDACT_IMAGE_PIXELS`) so the underlying pixels are erased, not
covered. Because pixel redaction rewrites the touched image, only those images
are re-encoded (JPEG, quality 92) to keep output sizes close to the original.

Verification re-renders the redacted region and OCRs it, so a passing check means
the text is genuinely gone.

## Threading and performance

- Swift concurrency throughout: services are actors, UI state is `@MainActor`.
- A single inference request at a time by default; reasoning and vision models
  are selected separately but not required to be resident together.
- Page thumbnails and renders are generated lazily; OCR is page-scoped.
- Engine calls are one-shot processes (no resident daemon) with explicit
  timeouts (inspect 120 s, execute 900 s).

## Extending

Add an operation in three places:

1. `operations.py`: `@operation("name")` handler + metadata entry.
2. `OperationCatalog.swift`: parameter schema and prompt description.
3. `ModificationPlanValidator.swift`: parameter validation (page bounds,
   required fields, safety rules).

No UI or planner changes are needed; the model learns the operation from the
catalog table injected into the system prompt.
