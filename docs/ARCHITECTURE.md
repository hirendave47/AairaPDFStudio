# Architecture

Aaira PDF Studio separates three concerns that must never blur:

1. **Understanding** — the local LLM interprets an instruction against the
   document and proposes operations (or produces a read-only analysis).
2. **Execution** — a fixed Python operation registry validates the payload and
   performs deterministic edits.
3. **Verification** — structural, textual, and visual checks decide whether the
   result may be exported.

```
SwiftUI UI  ──►  AppState (orchestration + tracked cancellation + multi-doc tabs)
                    │
                    ├─ PDFInspectionService ──► SHA-256 cache / Python "inspect"
                    ├─ OCRService (Vision / Tesseract + preprocessing) ──► SHA-256 cache
                    ├─ OMLXClient (InferenceGate) ──► POST /v1/chat/completions
                    ├─ ModificationPlanValidator + Python "validate_plan"
                    └─ PlanExecutionService ──► PythonBridge (JSON over stdio)
                                                    │
                                                    ├─ schemas.py (strict plan contract)
                                                    ├─ operations.py (25-op registry)
                                                    ├─ validate_pdf.py (QPDF, pdfinfo, pdffonts, render, text, rotation, hashes)
                                                    └─ compare_pdf.py (pixel diff, regions, overlays, optional SSIM)
```

## Modules

### Swift application

| File | Responsibility |
| --- | --- |
| `App/AairaPDFStudioApp.swift` | SwiftUI entry point, window, menu commands (including Merge, Analyze, Re-inspect, validation-gated Export), `--headless` exit handling |
| `ViewModels/AppState.swift` | Single source of truth: multi-document switcher, import → inspect → OCR → analyze/plan → double-validate → confirm → apply → export, cumulative undo/redo replay with rollback, sanitized diagnostics, memory readout |
| `Services/AppLogger.swift` | `os.Logger` wrapper with thread-safe `storeDocumentText` opt-in and redaction of bearer tokens, API keys, `/Users/<name>` paths, and sensitive JSON text keys |
| `Services/OMLXClient.swift` | `GET /v1/models`, `POST /v1/chat/completions`, streaming, multimodal JPEG messages, global FIFO cancellation-safe `InferenceGate` actor, thinking-mode toggle with automatic retry fallback, and JSON recovery from `reasoning_content` |
| `Services/AIPlanner.swift` | Builds context-budgeted prompt, attaches up to 2 low-confidence scanned pages (120 DPI JPEG) when a local vision model is configured (with fallback to the text model), extracts/decodes JSON, validates, retries once with findings, and implements read-only `analyzeDocument` |
| `Services/PromptLibrary.swift` | Loads `Resources/Prompts/*.txt`, computes character budget from the model's reported context length (defaulting to 32k when omitted), and prioritizes pages matching query tokens or explicit page references across the document |
| `Services/ModificationPlanValidator.swift` | Rejects unknown operations, unknown keys, malformed/out-of-range pages, deleting all pages, invalid rectangles/margins/opacity/regex/parameters, and unauthorized `merge_documents` paths; warns on unresolved or ambiguous targets and low-confidence OCR |
| `Services/PlanExecutionService.swift` | Sends the approved plan and safety limits to the engine, re-verifies that the source PDF SHA-256 is unchanged post-execution, runs visual comparison with overlay previews, and writes full `report.json` output |
| `Services/PythonBridge.swift` | JSON-over-stdio transport using `~/Library/Application Support/AairaPDFStudio/python-env` by default (with automatic fallback to legacy `~/Library/Application Support/AIPDFEditor/python-env` and optional user override) |
| `Services/ProcessRunner.swift` | Safe `Process` execution: argument arrays, Homebrew `PATH`, cancellation-safe bounded concurrency (`1...8`), timeout handling with thread-safe exit synchronization |
| `Services/TypographyService.swift` | Core Text font resolution (`regular`, `medium`, `semibold`, `bold`), font metrics, glyph coverage and fallback, and container fit evaluation |
| `Services/PDFInspectionService.swift` | Wraps `inspect` with SHA-256 disk caching, disk-space checks, PDF size/page limits, cryptographic signature / visual mark warnings, and restriction/damage/QPDF warnings |
| `Services/OCRService.swift` | Apple Vision `VNRecognizeTextRequest` and Tesseract bridge, top-left PDF coordinate conversion (`visionRectToPDFTopLeft`), rotation-safe rasterization with megapixel cap, CoreImage preprocessing (grayscale, contrast, denoise), word/line boxes, confidence scores, and JPEG data-URL rendering for vision fallback |
| `Services/PDFValidationService.swift` | Wraps `validate`, `validate_plan`, and `compare` (including diff overlay preview output) |
| `Services/DependencyManager.swift` | Discovers CLI tools (including Poppler's `pdffonts` and `pdftocairo`), checks Python `>= 3.11` (flagging older runtimes as outdated), probes required and optional Python packages (`cv2`, `pytesseract`, `skimage`), and surfaces active/legacy venv status |
| `Services/WorkspaceManager.swift` | Configurable working directory, per-job private directories, SHA-256 inspection and OCR disk caches (`caches/inspect/`, `caches/ocr/`), free disk space check, `mach_task_basic_info` memory readout, integrity hashing, and unified cleanup |
| `Models/*` | Codable models for documents, separated layout models (`DocumentLayout.swift`), settings, plans (capturing unknown keys), operations catalog (25 operations), OCR words/lines/results, categorized validation, and comparison |

UI is three columns: `DocumentSidebar` (open documents switcher, Merge action,
pages, metadata, applied edit steps, retry inspection, memory readout),
`PDFWorkspaceView`/`PDFViewer` (PDFKit via `NSViewRepresentable` with `NSCache`
thumbnails and **Original / Modified / Compare / Diff** modes), and
`AIEditorPanel` (instruction, **Analyze** output, plan review, low-confidence
OCR confirmation alert, validation status with re-validate link,
side outputs, progress, and logs). Settings is a separate scene exposing AI
endpoint/model selection, custom Python virtual environment, OCR engine and preprocessing,
compression mode (`lossless` / `balanced`), working directory, safety limits,
dependency status, and history clearing.

### Configuration

`AIConfig` (in `Models/AIModel.swift`) holds only the base URL, optional API key
(persisted in Keychain), and user-selected model IDs (empty by default until
discovered via `/v1/models`). Generation parameters such as `temperature` and
`max_tokens` are omitted from requests so the model backend's defaults apply.
`SettingsStore` persists preferences in `UserDefaults`, synchronizes
`AppLogger.storeDocumentText`, and stores any optional API key in the Keychain.
The base URL is restricted to loopback/`.local` hosts while
`localOnlyNetworking` is enabled.

### Python engine (`Resources/Python`)

| File | Responsibility |
| --- | --- |
| `main.py` | stdio protocol, `[PROGRESS]` emission, password-lock/path/disk-space enforcement, `validate_plan` preflight, and command dispatch: `doctor`, `catalog`, `inspect`, `validate_plan`, `extract_text`, `extract_tables`, `ocr`, `locate`, `execute`, `validate`, `compare`, `render`, `calc` |
| `schemas.py` | Strict plan validation for all 25 allowed operation types and their allowed keys using Pydantic v2 with `jsonschema` and stdlib fallback |
| `common.py` | Tool discovery, `run_tool` (argv only), stricter page-spec and color parsing, `sanitize_path` (with optional `allowed_roots`), disk-space and PDF size/page/pixel limits, log sanitization, `[PROGRESS]` emission, SHA-256 |
| `inspect_pdf.py` | Single-pass page classification, orientation, boxes, fonts, images, annotations, links, forms, TOC, permissions, signatures, per-page damage isolation (`damaged` / `corrupted_pdf`), optional `pikepdf` cross-check, and secondary verification (`pdfinfo`, `qpdf --check`, `pdffonts`) |
| `ocr_engine.py` | DPI/megapixel-guarded PNG rendering, optional image preprocessing, Tesseract TSV → lines/words with PDF-point rectangles, native-then-OCR `locate_text` with strict `exact` word-span matching |
| `layout_models.py` | Independent layout data structures (`RecognizedText`, `TextStyle`, `LayoutContainer`, `ParagraphBlock`, `DocumentSection`, `DocumentTable`, `ProtectedRegion`) separated from raw OCR |
| `layout_engine.py` | Deterministic table/border extraction (vector drawings + OpenCV/NumPy scanned ruling detection), cell containment resolution, column-consistent typography inference, and protected-region detection |
| `typography.py` | `fontTools` + PyMuPDF + ReportLab typography engine supporting explicit font families, Regular/Medium/Semibold/Bold weights, Unicode currency glyphs (`₹`, `€`, `£`), fallback, metrics, and container-bounded fitting |
| `table_layout.py` | ReportLab multi-page table and corrected revision draft builder using named reusable styles, explicit column widths, wrapped cells, and unsigned fresh-authorisation blocks |
| `operations.py` | Registry of 25 explicit operations (including `redact_region`, `extract_text`, `extract_tables`, `run_ocr`, `convert_amount_to_words`, and `generate_corrected_draft`), layout-constrained text insertion with checked return values, editable-by-default `fill_form`, `lossless` vs `balanced` `compress`, job-bounded side outputs, and gated `merge_documents` path checks |
| `validate_pdf.py` | Six-category validation (`structural`, `semantic`, `typography`, `layout`, `financial`, `integrity`) with severity and affected pages: QPDF `--check`, `pdfinfo`, Poppler `pdftoppm` render check, missing glyphs, column font/weight consistency, text overflow/clipping, overlapping spans, table border crossings/damage, pixel changes outside approved regions, calculation reconciliations, and signature/source integrity |
| `compare_pdf.py` | Rasterised pixel diff, connected-tile diff regions (up to 32 per page), pixel dimensions, blended crimson `diff-page-XXX.png` overlays, and optional `scikit-image` SSIM (`ssim_available`, `min_ssim`) |
| `calculations.py` | `Decimal` money math, equal-rate CGST/SGST reconciliation (flagging any penny drift if residual split is requested), VAT/IGST mode, line and aggregate tax rounding (`half_up`, `half_even`, `down`), `tax_by_rate`, multi-page `page_summaries`, `expected_*` reconciliation, Indian/international grouping, and amount-in-words |

The engine has no network code. It accepts only absolute paths, refuses `/`, the
home directory, job-directory escapes, overwriting the source PDF, and opening
password-encrypted PDFs (permission-restricted encryption flags without a user
password are advisory), and never evaluates strings as code.

## Request/response protocol

Request (stdin, one JSON object):

```json
{
  "command": "execute",
  "pdf": "/Users/me/Library/Application Support/AairaPDFStudio/jobs/<uuid>/source.pdf",
  "output": "/Users/me/Library/Application Support/AairaPDFStudio/jobs/<uuid>/modified.pdf",
  "args": {
    "schema_version": "1.0",
    "operations": [{"type": "remove_text", "target_text": "DRAFT", "pages": "all"}],
    "job_dir": "/Users/me/Library/Application Support/AairaPDFStudio/jobs/<uuid>",
    "ocr_language": "eng",
    "compression_level": "lossless",
    "image_quality": 92,
    "allow_user_paths": false
  },
  "requestID": "..."
}
```

Response (stdout, exactly one object; progress markers and diagnostics go to stderr):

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

Decoding tolerates code fences and surrounding prose while preserving any
unknown fields on each operation so validation can reject them explicitly.
In agent mode (`AIPlanner`), the model uses `read_page`, `search_document` (with
OCR-normalized fuzzy fallback), `calculate_totals` / `format_amount`, and
`inspect_page_image`, then calls `submit_plan`. `submit_plan` runs Swift
validation (including collision detection and `bbox` verification), optional
Python dry-run execution (`PlanExecutionService.dryRun`), and sliding-window
context compaction (`compactContextForMemory`) with automatic recovery on
`prefill_memory_exceeded`.

## Undo and redo

Applied plans are stored as a sequence of discrete steps (`appliedPlans`). Undo
and redo replay the surviving prefix cumulatively from the unmodified source PDF
using combined plans with step-prefixed operation IDs (`step-<n>-<id>`), rolling
back local UI state if replay fails.

## Scanned documents

For image-only pages, inspection triggers **two-phase sequential OCR**:

1. **Phase 1 (Apple Vision or Tesseract)**: Extracts line and whitespace-intact
   word bounding boxes (`[x0, y0, x1, y1]` in top-left PDF points), with a fast
   strict (`usesLanguageCorrection = false`) Vision pass on low-confidence or
   anomalous numeric lines.
2. **Phase 2 (Hybrid oMLX OCR, default)**: Sequentially crops uncertain or
   anomalous numeric lines and verifies them with a specialized oMLX OCR model
   (`PaddleOCR-VL-1.8-bf16` or `GLM-OCR-bf16`) while preserving Apple Vision's
   exact bounding boxes.

During Python execution, `locate_text` (and `locate_in_bbox_ocr` when an
explicit `bbox` is provided) maps target text back to PDF points and updates the
in-memory OCR sidecar across sequential operations. `replace_text`, `remove_text`,
and `redact_region` apply **true pixel redaction** (`PDF_REDACT_IMAGE_PIXELS`
with `PDF_REDACT_TEXT_NONE` on scanned pages so adjacent newly drawn rows are
not erased), and `_aligned_textbox` auto-fits single-line numbers without
wrapping at commas.

Verification re-renders affected pages and checks absent/present text with OCR
using the requested language.

## Threading and performance

- Swift concurrency with targeted strict checking (`SWIFT_STRICT_CONCURRENCY = targeted`): services are actors, UI state is `@MainActor`, and active UI operations run under a tracked cancellable task handle.
- `InferenceGate` serializes **all** model execution FIFO (Apple Vision, Tesseract, oMLX OCR, and oMLX LLM) so only one model runs at any time (`maxConcurrentTasks` defaults to `1`).
- `ProcessRunner` bounds concurrent subprocesses (`1...8`, default `1`).
- Inspection and OCR outputs are cached on disk keyed by source SHA-256 (and OCR settings), and sidebar thumbnails live in a bounded `NSCache` (150 items / 64 MB).
- Engine calls are one-shot processes (no resident daemon) with explicit timeouts.

## Extending

Add an operation in four places:

1. `Resources/Python/operations.py`: `@operation("name")` handler + enriched metadata entry.
2. `Resources/Python/schemas.py`: add the operation name to `ALLOWED_OPERATION_TYPES` and its contract to `OPERATION_ALLOWED_FIELDS`.
3. `AairaPDFStudio/Models/OperationCatalog.swift`: parameter schema and prompt description.
4. `AairaPDFStudio/Services/ModificationPlanValidator.swift`: parameter validation (page bounds, required fields, safety rules).

No UI changes are needed; the model learns the operation from the catalog
injected into the system prompt.
