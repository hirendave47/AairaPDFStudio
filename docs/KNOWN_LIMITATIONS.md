# Known limitations

Aaira PDF Studio favours safety and predictability over “magic”. These are the
limits you should know before relying on it.

## AI planning

- Plan quality depends on the selected local model and its context window. Small
  models may choose the wrong page or pick `contains` matching too broadly; the
  plan review step exists for this reason.
- Reasoning models can spend the entire token budget “thinking”. The client
  disables thinking via `chat_template_kwargs.enable_thinking=false` and falls
  back to the last JSON object in `reasoning_content`, but a model that ignores
  both controls may still return unusable output.
- The model never computes money. If a document needs recalculated totals, the
  app computes them with `calculations.py`; values that cannot be extracted are
  reported rather than guessed.
- Instructions are matched against extracted text/OCR. Handwriting and unusual
  fonts may be misread; low confidence is surfaced, not hidden.

## PDF editing

- **Text-based PDFs**: `remove_text`/`replace_text` rely on native text spans.
  Text converted to outlines, unusual encodings, or text inside form XObjects may
  not be found. Editing re-flows nothing: replacement text is drawn at the same
  position and may not match the original font metrics exactly.
- **Scanned PDFs**: edits are pixel redactions in white. On coloured or textured
  backgrounds a white rectangle may be visible; the plan warns about this.
  Genuine redaction removes pixels permanently, so it cannot be undone in the
  output.
- Whole-page re-rendering is never used for edits; however, pixel redaction does
  re-encode the *affected* images, so their compression changes (lossless
  processing elsewhere is preserved).
- Adding a searchable OCR layer requires OCRmyPDF; without it the operation
  reports a warning and is skipped.
- Font embedding is preserved, but newly inserted text uses the standard Helvetica
  base font unless the original span can be matched.

## Verification

- Structural checks use QPDF and Poppler; if either is missing the check is a
  warning, not a pass.
- Visual comparison compares rasterised pages at 100 dpi. Anti-aliasing and JPEG
  re-encoding can produce small differences on untouched pages; the report shows
  regions and percentages so you can judge them.
- Exported documents are verified for structure, page count, absent/present text,
  rotation and rendering. They are **not** a guarantee of legal or accounting
  correctness.

## Signatures and official documents

- Cryptographic signatures are detected and the app warns before any operation
  that would invalidate them. Existing signatures and stamps are never copied to
  modified output.
- The app does not provide fresh digital signatures. Materially changed official
  documents should be re-authorised through the proper process; the tool produces
  transparent drafts, not signed originals.
- Encrypted or permission-restricted PDFs are rejected; the app does not bypass
  encryption.

## Platform

- macOS 14+ on Apple Silicon only. No Intel build is produced.
- The app is ad-hoc signed for local use. Distribution requires Developer ID
  signing, notarisation and a hardened-runtime review.
- Homebrew tools are probed in `/opt/homebrew/bin`, `/usr/local/bin` and system
  paths; custom install locations are not searched.
- The Python engine is a short-lived process per command. Very large documents
  mean repeated startup cost; a resident worker is a possible future optimisation.
- PyMuPDF is AGPL-3.0 or commercial. Distributing this app as closed source
  requires a commercial licence.

## Tested environment

- macOS 27.2.1 (26B131), Apple Silicon, Xcode 26.
- oMLX 0.8.6 with `unsloth_Qwen4-35B-A3B-UD-MLX-4bit`.
- Poppler 26.12.0, QPDF 12.4.3, Tesseract 5.5.5, Ghostscript 10.08.1.
- 3-page scanned invoice: stamp removed on all pages, output validated.
