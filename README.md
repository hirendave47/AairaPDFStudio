# Aaira PDF Studio

A native macOS application for editing PDF documents with a **local** AI model.
The AI reads your instruction together with the extracted document structure and
returns a structured JSON *modification plan*; a deterministic Python engine
then executes only the approved operations and a validation pass verifies the
result. Nothing leaves the Mac.

- **UI**: SwiftUI + AppKit + PDFKit (three-column desktop layout)
- **AI**: any OpenAI-compatible local server (oMLX by default on `http://127.0.0.1:8000/v1`)
- **Engine**: Python 3 + PyMuPDF, Poppler, QPDF, Tesseract, optional Ghostscript/OCRmyPDF
- **Minimum OS**: macOS 14 · **Architecture**: Apple Silicon (arm64)

---

## Why a plan instead of AI-generated code

The model never touches the file system and never writes scripts. It receives
document metadata, extracted text/OCR snippets and a fixed operation catalog, and
it must answer with JSON matching a schema. The app validates every field (page
numbers, target text, coordinates, operation names) and only then hands the
approved operations to the Python engine. This keeps results predictable and
auditable, and makes prompt-injection inside a PDF harmless.

## Features

- Import PDFs by button or drag-and-drop; original files are never modified.
- Per-page inspection and classification (text / scanned / hybrid / empty),
  plus fonts, images, forms, bookmarks, encryption and signature status.
- Apple Vision OCR for scanned pages (Tesseract as secondary engine, with
  confidence scores and bounding boxes).
- Structured modification plans with review before execution.
- Side-by-side original/modified preview and per-page pixel-difference report.
- Export with a validation report (QPDF structure check, page count, text
  presence/absence, rotation, render check, checksums).
- Deterministic financial calculations (`Decimal`) with Indian/international
  formatting and amount-in-words.
- Local-only networking by default (loopback or `.local` hosts), Keychain for
  the optional API key, per-job private workspaces.
- Headless CLI mode for automation and CI.

## Requirements

| Component | Notes |
| --- | --- |
| macOS 14+ on Apple Silicon | |
| Xcode 15+ (command line tools) | to build |
| Python 3.11+ | dedicated venv, never system Python |
| Poppler (`pdfinfo`, `pdftotext`, …) | `brew install poppler` |
| QPDF | `brew install qpdf` |
| Tesseract | `brew install tesseract` |
| Ghostscript (optional) | `brew install ghostscript` |
| OCRmyPDF / MuPDF / ImageMagick (optional) | `brew install ocrmypdf mupdf-tools imagemagick` |
| oMLX or another OpenAI-compatible server | `http://127.0.0.1:8000/v1` |

## Setup

```bash
# 1. Command-line tools + dedicated Python environment (asks for confirmation)
Scripts/install_dependencies.sh

# 2. Verify everything is visible to the app
Scripts/verify_dependencies.sh

# 3. Build and stage the app
Scripts/build_app.sh            # Release, staged at "build/Aaira PDF Studio.app"
```

`install_dependencies.sh` installs Homebrew formulae and Python packages into
`~/Library/Application Support/AIPDFEditor/python-env` using the pinned
`Resources/Python/requirements.txt`. It never writes into the system Python.

Open the app, then in **Settings → AI**:

1. Keep or change the base URL (default `http://127.0.0.1:8000/v1`).
2. Press **Test connection** — models are discovered from `GET /v1/models`
   (no model names are hardcoded).
3. Pick a reasoning model. Optionally pick a vision model.
4. Choose temperature (0.1–0.2 works well for planning) and max tokens.

## Usage

1. **Open** a PDF (⌘O) or drop it on the window.
2. The sidebar shows pages, classification and metadata; scanned pages are
   OCR'd automatically.
3. Type an instruction in the right panel, e.g.
   *“Remove the text ‘UNSIGNED CORRECTED DRAFT’ from every page and add page
   numbers at the bottom centre.”*
4. **Generate Plan** — review every proposed operation, its page and target.
5. **Apply Approved Changes** — the engine executes, then validates.
6. Compare original/modified, then **Save As / Export**. The validation report
   and checksums are written next to the output.

Use the toolbar to compare, open document information, undo to the original,
and change settings. Everything is keyboard accessible.

## Headless mode

The same services are available from the terminal, which is how the automated
end-to-end tests drive the app:

```bash
"build/Aaira PDF Studio.app/Contents/MacOS/Aaira PDF Studio" \
  --headless \
  --pdf /absolute/path/invoice.pdf \
  --instruction 'Remove the text "UNSIGNED CORRECTED DRAFT" from every page.' \
  --output /absolute/path/invoice-corrected.pdf \
  --report /absolute/path/report.json \
  --model unsloth_Qwen4-35B-A3B-UD-MLX-4bit \
  --pretty
```

It prints one JSON object: source/output paths and SHA-256 checksums, page count,
verification status and checks, changed pages, executed operations, the plan and
the model used. Exit codes: `0` success, `64` usage, `66` missing PDF,
`70` inspection, `71` planning, `72` plan validation, `73` execution,
`74` export, `75` verification failed.

## Tests

```bash
# Python engine (creates all fixtures itself; requires tesseract for OCR tests)
cd Resources/Python
"$HOME/Library/Application Support/AIPDFEditor/python-env/bin/python" -m pytest

# or
Scripts/run_tests.sh
```

The suite covers calculations, page specifications, path hygiene, inspection and
classification, every core operation, validation, visual comparison, OCR and the
JSON stdio protocol — 59 tests, no network, no dependence on a local model.

Synthetic demo documents live in `Fixtures/` (text report, ruled invoice, scanned
invoice, mixed orientation). Regenerate them with:

```bash
"$HOME/Library/Application Support/AIPDFEditor/python-env/bin/python" Scripts/make_fixtures.py
```

## Project layout

```
AairaPDFStudio/
├── AairaPDFStudio/            Swift app (App, Models, Services, ViewModels, Views)
│   ├── Services/OMLXClient.swift        OpenAI-compatible client (thinking-safe)
│   ├── Services/AIPlanner.swift         prompt → JSON → validated plan
│   ├── Services/ProcessRunner.swift     safe Process execution (args, timeout)
│   └── Support/HeadlessRunner.swift     --headless CLI
├── Resources/Python/          deterministic engine + pytest suite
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

- Documents, OCR text, images and instructions stay on the machine; the client
  refuses non-loopback hosts while “local-only networking” is enabled.
- No shell strings are ever built. Tools run with argument arrays, absolute
  paths, timeouts and cancellation.
- The engine refuses relative paths, `/`, the home directory and overwriting the
  source PDF.
- Model output is treated as untrusted data: unknown operations, out-of-range
  pages, invalid rectangles and unverified values are rejected.
- Documents containing cryptographic signatures are flagged; the app will not
  silently invalidate them.

## Licensing

PyMuPDF is **AGPL-3.0** (or commercial). Review the license before distributing
this application as closed-source software. Poppler (GPL), QPDF (Apache-2.0),
Tesseract (Apache-2.0) and Ghostscript (AGPL) have their own terms.
