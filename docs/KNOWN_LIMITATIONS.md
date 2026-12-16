# Known limitations

Aaira PDF Studio favours safety and predictability over “magic”. These are the
limits you should know before relying on it.

## AI planning

- Plan quality depends on the selected local model and its context window. The
  prompt builder scales excerpts to the configured context window and
  prioritizes pages matching query terms or explicit page mentions, but very
  long PDFs will still be sampled; the plan review step exists for this reason.
- Reasoning models can spend the entire token budget “thinking”. The client
  disables thinking via `chat_template_kwargs.enable_thinking=false` (retrying
  without that field when a server rejects it) and falls back to the last JSON
  object in `reasoning_content`, but a model that ignores both controls may
  still return unusable output.
- The model never computes money. If a document needs recalculated totals, the
  app computes them with `calculations.py`; values that cannot be extracted are
  reported rather than guessed.
- Instructions are matched against extracted text/OCR, with optional local
  vision-model fallback for up to 2 scanned pages whose OCR confidence is below
  `0.55` (falling back to the text model if the endpoint reports vision is
  unsupported). Handwriting and unusual fonts may still be misread; low
  confidence is surfaced, not hidden.

## PDF editing

- **Text-based PDFs**: `remove_text`/`replace_text` rely on native text spans.
  Text converted to outlines, unusual encodings, or text inside form XObjects may
  not be found. Editing re-flows nothing: replacement text is drawn at the same
  position and may not match the original font metrics exactly.
- **Scanned PDFs**: edits and `redact_region` use pixel redactions in white (or
  the configured fill color). On coloured or textured backgrounds a solid
  rectangle may be visible; the plan warns about this. Genuine redaction removes
  pixels permanently, so it cannot be undone in the exported output.
- **Compression modes**: `lossless` avoids image re-encoding (`rewrite_images`
  is skipped) and therefore achieves smaller reductions on image-heavy scans;
  `balanced` re-encodes raster images as JPEG using the configured image quality
  (and optional Ghostscript processing cleans up temporary files after execution).
- **OCR preprocessing**: CoreImage preprocessing (grayscale, contrast, denoise)
  is applied natively during Apple Vision OCR and Tesseract rendering. Deskew
  and advanced Python-side preprocessing require the optional packages listed in
  `Resources/Python/requirements-optional.txt` (`opencv-python-headless`,
  `pytesseract`).
- **Form filling**: `fill_form` keeps fields editable by default; pass
  `flatten: true` only when you intentionally want static flattened appearance
  streams.
- Adding a searchable OCR layer (`add_searchable_text`) requires OCRmyPDF;
  without it the operation reports a warning and is skipped.
- Font embedding is preserved. Newly inserted text uses system macOS fonts
  (`Helvetica Neue`, `Avenir Next`, `Times New Roman`, `Courier New`, `SF Mono`)
  via `fontTools` + PyMuPDF/ReportLab for Regular, Medium, Semibold, and Bold
  weights with Unicode currency support (`₹`, `€`, `£`), falling back to
  Base-14 fonts only when system fonts are unavailable.

## Verification

- Structural checks use QPDF and Poppler (`pdfinfo`, `pdffonts`, `pdftoppm`); if
  a tool is missing the corresponding check is reported as a warning rather than
  a pass.
- Visual comparison rasterises pages under a megapixel ceiling (so oversized
  pages scale DPI down proportionally) and generates connected diff regions (up
  to 32 per page) plus crimson overlay PNGs. Anti-aliasing and JPEG re-encoding
  can produce minor differences on untouched pages.
- Structural similarity (SSIM) scores are optional and populated only when
  `scikit-image` is installed in the Python environment (`ssim_available`);
  validation does not rely solely on whole-page SSIM and independently checks
  text overflow, overlapping spans, table border crossings, missing glyphs,
  font consistency, and unapproved pixel diffs.
- Exported documents are blocked when any critical validation check fails across
  the six validation categories (Structural, Semantic, Typography, Layout,
  Financial, and Document Integrity). They are **not** a guarantee of legal or
  accounting correctness.

## Signatures and official documents

- Cryptographic signatures (`pdfsig` + PDF signature widgets) and visual
  authorization marks/stamps are detected separately. Modifying a signed
  document surfaces inspection warnings, plan warnings, apply-time
  confirmation, and an integrity validation finding, while preserving the
  original signed PDF untouched. Existing signatures and stamps are never
  copied to modified output.
- The app does not provide fresh digital signatures. Materially changed official
  documents should be re-authorised through the proper process; the tool produces
  transparent drafts, not signed originals.
- Permission-restricted PDFs (encryption flags that deny modification) are
  processed like any other document; the flags are advisory and the app no
  longer refuses mutating operations because of them. Password-encrypted PDFs
  still cannot be opened or modified.

## Platform

- macOS 14+ on Apple Silicon only. No Intel build is produced.
- The app is ad-hoc signed for local use. Distribution requires Developer ID
  signing, notarisation and a hardened-runtime review.
- Homebrew tools are probed in `/opt/homebrew/bin`, `/usr/local/bin` and system
  paths; custom install locations are not searched (a custom Python virtual
  environment folder can be configured in **Settings**).
- Default environment and workspace data live under
  `~/Library/Application Support/AairaPDFStudio`, with automatic read fallback
  to the legacy `~/Library/Application Support/AIPDFEditor/python-env` virtual
  environment when present.
- The Python engine is a short-lived process per command, mitigated by SHA-256
  on-disk caching for inspection and OCR. Very large documents still incur
  process startup overhead during execution; a resident worker is a possible
  future optimisation.
- PyMuPDF is AGPL-3.0 or commercial. Distributing this app as closed source
  requires a commercial licence.

## Tested environment

- macOS 27.2.1 (26B131), Apple Silicon, Xcode 26.
- oMLX 0.8.6 with `unsloth_Qwen4-35B-A3B-UD-MLX-4bit`.
- Poppler 26.12.0, QPDF 12.4.3, Tesseract 5.5.5, Ghostscript 10.08.1.
- 3-page scanned invoice: stamp removed on all pages, output validated.
