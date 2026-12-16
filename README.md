# Aaira PDF Studio

A native macOS application for editing PDF documents with a **local** AI model.
The AI reads your instruction together with the extracted document structure and
returns a structured JSON *modification plan*; a deterministic Python engine
then validates and executes only the approved operations, and a validation pass
verifies the result. Nothing leaves the Mac.

- **UI**: SwiftUI + AppKit + PDFKit + Core Text (three-column desktop layout)
- **AI**: any OpenAI-compatible local server (oMLX by default on `http://127.0.0.1:8000/v1`)
- **Engine**: Python 3.11+ with PyMuPDF, ReportLab, fontTools, Poppler, QPDF, Tesseract, plus optional Ghostscript, OCRmyPDF, OpenCV, `pytesseract`, and `scikit-image`
- **Minimum OS**: macOS 14 · **Architecture**: Apple Silicon (arm64)

---

## Why a plan instead of AI-generated code

The model never touches the file system and never writes scripts. It receives
document metadata, prioritized text/OCR excerpts sized to the configured context
window, and a fixed operation catalog of 25 operations, and must answer with
JSON matching a strict schema (unknown keys are rejected). Both the Swift
validator and the Python schema validator (`validate_plan`) check every field
(page numbers, target text, coordinates, operation names, permissions) before
execution. This keeps results predictable and auditable, and isolates edits from
prompt injection inside a PDF.

## Features

- Open one or more PDFs by button or drag-and-drop and switch between open
  documents in the sidebar; original files are never modified.
- Native **Merge PDFs…** workflow with explicit path authorization (`allow_user_paths`).
- Per-page inspection and classification (text / scanned / hybrid / empty /
  damaged), orientation, fonts, images, annotations, links, forms, bookmarks,
  encryption, signature status, and secondary CLI verification (`pdfinfo`,
  `qpdf --check`, `pdffonts`), cached by source SHA-256.
- **Hybrid OCR (default)**: Apple Vision (exact bounding boxes + strict numeric pass) paired with specialized oMLX OCR models (`PaddleOCR-VL-1.8-bf16` or `GLM-OCR-bf16`), plus Tesseract fallback, CoreImage / optional OpenCV preprocessing, and SHA-256 caching.
- **Agentic planning with dry-run verification**: Multi-step tool-calling loop (`read_page`, `search_document` with fuzzy OCR fallback, deterministic Python `calculate_totals`, and `submit_plan` dry-run verification against the real PDF), plus post-execution **Fix with AI** repair.
- Four workspace viewer modes: **Original**, **Modified**, **Compare**
  (synchronized side-by-side), and **Diff** (blended crimson overlay images with
  changed-pixel percentages, connected diff regions, and optional SSIM).
- Cumulative edit history with undo/redo replay and rollback on failure.
- Validation-gated export across six categories (**Structural**, **Semantic**,
  **Typography**, **Layout**, **Financial**, and **Document Integrity**):
  **Save As / Export** is blocked when any critical check fails, and source
  overwrites are refused. Export writes the categorized validation report and
  checksums alongside the output, and side outputs (extracted pages, text,
  tables, drafts) can be revealed or saved directly from the panel.
- Typography and layout constraint engine: Apple Core Text + Python `fontTools`
  with Regular/Medium/Semibold/Bold weights, Unicode currency support (`₹`, `€`, `£`),
  column-consistent sizing/weight inference, cell boundary containment, and
  ReportLab table generation for corrected drafts.
- Deterministic financial calculations (`Decimal`) with equal-rate CGST/SGST
  reconciliation (no silent penny-drift alteration), VAT/IGST support,
  per-line and aggregate rounding modes (`half_up`, `half_even`, `down`),
  per-rate tax totals, multi-page summary reconciliation, Indian/international
  grouping, and amount-in-words.
- Local-only networking by default (loopback or `.local` hosts), Keychain for
  the optional API key, sanitized `os.Logger` diagnostics with an opt-in toggle
  for storing document text, and per-job private workspaces.
- Headless CLI mode for automation and CI.

## Requirements

| Component | Notes |
| --- | --- |
| macOS 14+ on Apple Silicon | |
| Xcode 15+ (full app for `xcodebuild` / XCTest) | to build and run Swift tests |
| Python 3.11+ | dedicated venv, never system Python |
| Poppler (`pdfinfo`, `pdftotext`, `pdffonts`, `pdftocairo`, …) | `brew install poppler` |
| QPDF | `brew install qpdf` |
| Tesseract | `brew install tesseract` |
| Ghostscript / OCRmyPDF (optional) | installed with `Scripts/install_dependencies.sh --with-optional` |
| `opencv-python-headless`, `pytesseract`, `scikit-image` (optional) | `Resources/Python/requirements-optional.txt` (installed with `--with-optional`) |
| oMLX or another OpenAI-compatible server | `http://127.0.0.1:8000/v1` |

## Setup

```bash
# 1. Core CLI tools + dedicated Python environment (prompts for confirmation; pass --yes to skip)
Scripts/install_dependencies.sh

#    Optional: include Ghostscript, OCRmyPDF, and optional Python extras
Scripts/install_dependencies.sh --with-optional

# 2. Verify everything is visible to the app
Scripts/verify_dependencies.sh

# 3. Build and stage the app (strips Python tests and caches before signing)
Scripts/build_app.sh            # Release, staged at "build/Aaira PDF Studio.app"
```

### Supported Python Versions & Troubleshooting

- **Supported Python versions**: Python **3.11–3.15** inside the dedicated virtual environment at `~/Library/Application Support/AairaPDFStudio/python-env`. **Python 3.14 (`python@3.14`)** is recommended for precompiled ARM64 wheel availability.
- **Explicit runtime selection**: Pass `--python python@3.14` (or a path to any Python 3.11+ binary) to `Scripts/install_dependencies.sh` without modifying your global Homebrew `python3` symlink:
  ```bash
  Scripts/install_dependencies.sh --yes --with-optional --python python@3.14
  ```
- **Broken virtual environment after a Homebrew Python upgrade**: If Homebrew upgrades Python and the existing venv fails to start or import modules, `DependencyManager` flags the venv as broken in **Settings -> Dependencies**. Safely recreate it with:
  ```bash
  Scripts/install_dependencies.sh --recreate-venv --with-optional --yes
  ```
- **`scikit-image` source build / `env: python: No such file or directory`**: The installer prepends `$VENV/bin` to `PATH`, prefers precompiled wheels (`--prefer-binary`), and installs each optional package independently so one optional failure never aborts core installation. If `scikit-image` is unavailable, Aaira PDF Studio automatically falls back to its built-in OpenCV/NumPy SSIM comparison engine.

`install_dependencies.sh` installs Homebrew formulae and Python packages into
`~/Library/Application Support/AairaPDFStudio/python-env` using the pinned
`Resources/Python/requirements.txt` (it never writes into system Python). If an
existing environment is present at the legacy path
`~/Library/Application Support/AIPDFEditor/python-env`, the app and helper
scripts automatically fall back to it unless you set a custom virtual
environment path in **Settings**.

Open the app, then in **Settings → AI**:

1. Keep or change the base URL (default `http://127.0.0.1:8000/v1`).
2. Press **Test connection** — models are discovered dynamically from
   `GET /v1/models` (no model IDs are hardcoded).
3. Pick a reasoning model (e.g. a Qwen4 35B MLX model). Optionally pick a vision model for `inspect_page_image` and **Attach scanned page images** (enabled by default for scanned PDFs).
4. In **Settings → OCR** (or directly from the **AI Assistant** sidebar), keep **Preferred engine** on **Hybrid: Apple Vision + oMLX OCR** and choose `PaddleOCR-VL-1.8-bf16` (auto-selected if available) or `GLM-OCR-bf16`.

### Recommended local models for oMLX

Aaira PDF Studio discovers all models exposed by your local oMLX server (`GET /v1/models`). On a 36 GB Apple Silicon Mac, pairing a general reasoning model with a lightweight specialized OCR model gives the best digit accuracy and memory safety:

| Role | Recommended Model | Size | Notes |
| --- | --- | --- | --- |
| Reasoning & planning | `unsloth/Qwen4-35B-A3B-UD-MLX-4bit` (or similar 4-bit MLX) | ~25 GB | Understands instructions, tables, and multi-step plans |
| Primary OCR verification | `mlx-community/PaddleOCR-VL-1.8-bf16` | 1.70 GB | Highest accuracy on dense tax/invoice tables; auto-selected in Hybrid mode |
| Secondary OCR verification | `mlx-community/GLM-OCR-bf16` | 2.07 GB | Strong alternative for structured/table OCR verification |

Download the specialized OCR models with the Hugging Face CLI (`hf`) and point oMLX's model directory to them:

```bash
# Primary OCR verification model (recommended)
hf download mlx-community/PaddleOCR-VL-1.8-bf16 \
  --local-dir ~/models/PaddleOCR-VL-1.8-bf16

# Optional secondary OCR verification model
hf download mlx-community/GLM-OCR-bf16 \
  --local-dir ~/models/GLM-OCR-bf16
```

Once registered in oMLX (`127.0.0.1:8000`), click the refresh button in Aaira PDF Studio's **AI Assistant** sidebar: `PaddleOCR-VL-1.8-bf16` is automatically selected for Hybrid OCR, and all model calls (Apple Vision, oMLX OCR, and oMLX LLM) run **strictly one model at a time (sequentially)** via `InferenceGate` to avoid memory contention.

## Usage

1. **Open** one or more PDFs (⌘O) or drop them anywhere on the workspace.
2. The sidebar lists open documents, pages, classification, metadata, applied
   edit steps, and current app memory usage; scanned pages are OCR'd using your
   configured engine.
3. Click **Analyze** for a read-only summary, or type an instruction in the
   right panel, e.g.
   *“Remove the text ‘UNSIGNED CORRECTED DRAFT’ from every page and add page
   numbers at the bottom centre.”*
4. **Generate Plan** — review every proposed operation, its page, target, and
   validation badges.
5. **Apply Approved Changes** — confirm any low-confidence OCR warning;
   the engine executes and runs verification.
6. Switch across **Original**, **Modified**, **Compare**, and **Diff**, inspect
   or save any side outputs, and then **Save As / Export** once validation
   passes. The validation report and checksums are written alongside the output.

Use the toolbar and menu commands to merge PDFs, re-inspect the active document,
open document information, undo/redo steps, cancel active work, and adjust
settings.

## Headless mode

The same services are available from the terminal for automation:

```bash
"build/Aaira PDF Studio.app/Contents/MacOS/Aaira PDF Studio" \
  --headless \
  --pdf /absolute/path/document.pdf \
  --instruction 'Remove the text "UNSIGNED CORRECTED DRAFT" from every page.' \
  --output /absolute/path/document-corrected.pdf \
  --report /absolute/path/report.json \
  --model <your-local-model-id> \
  --pretty
```

It prints one JSON object: source/output paths and SHA-256 checksums, page count,
verification status and checks, changed pages, executed operations, the plan,
and the model used. The output file is only copied when verification passes and
never overwrites the source PDF. Exit codes: `0` success, `64` usage, `66`
missing PDF, `70` inspection, `71` planning, `72` plan validation, `73`
execution, `74` export, `75` verification failed.

## Tests

```bash
# Python engine suite (creates its own fixtures; requires Tesseract for OCR tests)
Scripts/run_tests.sh

# Python engine + Swift XCTest target (requires full Xcode)
Scripts/run_tests.sh --with-swift
```

`Scripts/run_tests.sh` automatically checks
`~/Library/Application Support/AairaPDFStudio/python-env`, falls back to the
legacy `~/Library/Application Support/AIPDFEditor/python-env`, and otherwise
uses `python3`. The Python suite covers schema validation, calculations, page
specifications, path hygiene, inspection and classification, operations,
validation, visual comparison, OCR, and the JSON stdio protocol with no network
or local model required.

Synthetic demo documents live in `Fixtures/` (text report, ruled invoice,
scanned invoice, mixed orientation, hybrid, fillable form, and encrypted sample).
Regenerate them with:

```bash
"$HOME/Library/Application Support/AairaPDFStudio/python-env/bin/python" Scripts/make_fixtures.py
```

## Project layout

```
AairaPDFStudio/
├── AairaPDFStudio/            Swift app (App, Assets.xcassets, Models, Services, Support, ViewModels, Views)
│   ├── Assets.xcassets/AppIcon.appiconset/  macOS app icon renditions (16–1024 px)
│   ├── Services/AppLogger.swift         sanitized os.Logger wrapper
│   ├── Services/OMLXClient.swift        OpenAI-compatible client (InferenceGate, thinking-safe, vision)
│   ├── Services/AIPlanner.swift         prompt → JSON → validated plan + read-only analysis
│   ├── Services/ProcessRunner.swift     bounded, safe Process execution (args, timeout)
│   └── Support/HeadlessRunner.swift     --headless CLI
├── Tests/SwiftTests/          XCTest unit test suite (AairaPDFStudioTests target)
├── Resources/Branding/        original source artwork (AairaPDFStudioLogo.png)
├── Resources/Python/          deterministic engine, schemas, requirements, and pytest suite
├── Resources/Prompts/         system and retry prompts (plain text)
├── Scripts/                   install / verify / build / test / fixtures scripts
├── Fixtures/                  synthetic sample PDFs
├── Config/Info.plist
└── docs/ARCHITECTURE.md, docs/KNOWN_LIMITATIONS.md
```

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for the data flow and
[docs/KNOWN_LIMITATIONS.md](docs/KNOWN_LIMITATIONS.md) before relying on the app
for signed or financial documents.

## Privacy and security

- Documents, OCR text, images, and instructions stay on the machine; the client
  refuses non-loopback hosts while “local-only networking” is enabled.
- No shell strings are ever built. Tools run with argument arrays, absolute
  paths, bounded concurrency, timeouts, and cancellation.
- The engine refuses relative paths, `/`, the home directory, job-directory
  escapes, overwriting the source PDF, and opening password-encrypted PDFs
  (permission-restricted flags without a user password are treated as advisory).
- Model output is treated as untrusted data: unknown operations, unknown keys,
  out-of-range pages, invalid rectangles, unauthorized file paths, and invalid
  parameters are rejected.
- Cryptographic signature fields and visual authorization marks/stamps are
  detected separately during inspection; mutating a signed or stamped PDF emits
  plan and inspection warnings, prompts for apply-time confirmation, records an
  integrity validation finding, and preserves the original signed document
  untouched without copying signatures or stamps to corrected outputs.
- Diagnostic logs redact bearer tokens, API keys, home-directory usernames, and
  document text fields by default.

## Licensing

PyMuPDF is **AGPL-3.0** (or commercial). Review the license before distributing
this application as closed-source software. Poppler (GPL), QPDF (Apache-2.0),
Tesseract (Apache-2.0), and Ghostscript (AGPL) have their own terms.
