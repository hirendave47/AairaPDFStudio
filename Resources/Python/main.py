"""Entry point of the Aaira PDF Studio Python engine.

Protocol: one JSON request on stdin (or ``--request <file>``) and exactly one
JSON response on stdout. Diagnostics go to stderr. All paths are absolute and
must live inside the job workspace created by the Swift application.
"""

from __future__ import annotations

import hashlib
import json
import os
import subprocess
import sys
import time
import traceback
from pathlib import Path

import pymupdf

from common import (EngineError, MAX_PAGE_COUNT_DEFAULT, MAX_PDF_BYTES_DEFAULT,
                    check_disk_space, emit_progress, find_tool, log, resolve_pages,
                    sanitize_path, sha256_file, validate_pdf_size, write_json_response)
from compare_pdf import compare_documents, render_pages
from inspect_pdf import inspect_document, text_pages
from ocr_engine import load_ocr_sidecar, locate_text, ocr_available, ocr_page_text
from operations import OPERATIONS, catalog, execute_operation
from schemas import validate_plan_payload
from validate_pdf import validate_document


def read_request() -> dict:
    if "--request" in sys.argv:
        index = sys.argv.index("--request")
        with open(sys.argv[index + 1], "r", encoding="utf-8") as handle:
            return json.load(handle)
    raw = sys.stdin.read()
    if not raw.strip():
        raise EngineError("No request received on stdin", "invalid_request")
    return json.loads(raw)


def _doctor() -> dict:
    tools = {}
    for name in ("qpdf", "pdfinfo", "pdftotext", "pdfimages", "pdffonts", "pdftoppm",
                 "pdftocairo", "pdfsig", "tesseract", "ocrmypdf", "gs", "mutool", "magick"):
        path = find_tool(name)
        version = None
        if path:
            try:
                if name in ("gs", "magick"):
                    flag = "-version"
                elif name in ("pdfinfo", "pdftotext", "pdfimages", "pdffonts", "pdftoppm", "pdftocairo", "pdfsig", "mutool"):
                    flag = "-v"
                else:
                    flag = "--version"
                proc = subprocess.run([path, flag], capture_output=True, timeout=20)
                raw_out = proc.stdout if proc.stdout.strip() else proc.stderr
                text = (raw_out or b"").decode("utf-8", "replace")
                version = text.splitlines()[0].strip() if text.strip() else None
            except Exception:
                version = None
        tools[name] = {"available": bool(path), "path": path, "version": version}
    packages = {}
    for module in ("pymupdf", "pikepdf", "pypdf", "pdfplumber", "PIL", "numpy",
                   "reportlab", "pydantic", "jsonschema", "num2words", "fontTools",
                   "cv2", "pytesseract", "skimage"):
        try:
            imported = __import__(module)
            packages[module] = getattr(imported, "__version__", "installed")
        except Exception:
            packages[module] = None
    return {
        "python": sys.version.split()[0],
        "executable": sys.executable,
        "tools": tools,
        "packages": packages,
        "ocr_available": ocr_available(),
    }


def _execute(request: dict) -> dict:
    source = sanitize_path(request["pdf"])
    if not source.is_file():
        raise EngineError(f"Source PDF not found: {source.name}", "file_not_found")
    args = request.get("args") or {}
    max_pdf_bytes = int(args.get("max_pdf_bytes") or MAX_PDF_BYTES_DEFAULT)
    max_page_count = int(args.get("max_page_count") or MAX_PAGE_COUNT_DEFAULT)
    validate_pdf_size(source, max_pdf_bytes)

    output = request.get("output")
    output_path = sanitize_path(output) if output else None
    if output_path and output_path == source:
        raise EngineError("Refusing to overwrite the original PDF", "invalid_output")

    operations = args.get("operations") or []
    if not operations:
        raise EngineError("No operations supplied", "invalid_operation")

    job_dir = sanitize_path(args.get("job_dir") or str(source.parent / "workspace"))
    check_disk_space(job_dir)
    job_dir.mkdir(parents=True, exist_ok=True)
    source_sha = sha256_file(source)

    try:
        doc = pymupdf.open(str(source))
    except Exception as exc:
        raise EngineError(f"Could not open source PDF: {exc}", "corrupted_pdf") from exc

    try:
        if doc.needs_pass:
            raise EngineError("Cannot modify an encrypted PDF", "encrypted_document")
        if max_page_count > 0 and doc.page_count > max_page_count:
            raise EngineError(
                f"Document has {doc.page_count} pages, exceeding the {max_page_count}-page limit.",
                "too_many_pages",
            )

        allow_user_paths = bool(args.get("allow_user_paths", False))
        # Validate against Pydantic / jsonschema / strict rules before executing anything.
        validate_plan_payload(
            {"operations": operations, "schema_version": args.get("schema_version", "1.0")},
            page_count=doc.page_count,
            allow_paths=allow_user_paths,
        )

        original_sizes = {
            str(i + 1): (round(doc[i].rect.width, 2), round(doc[i].rect.height, 2))
            for i in range(doc.page_count)
        }
        original_text_hashes = {
            str(i + 1): hashlib.sha256(doc[i].get_text("text").encode("utf-8")).hexdigest()
            for i in range(doc.page_count)
            if doc[i].get_text("text").strip()
        }
        source_has_sig_fields = False
        try:
            sig_flags = doc.get_sigflags()
            source_has_sig_fields = bool(sig_flags is not None and sig_flags > 0)
            if not source_has_sig_fields:
                for page in doc:
                    if any(getattr(w, "field_type", None) == pymupdf.PDF_WIDGET_TYPE_SIGNATURE for w in (page.widgets() or [])):
                        source_has_sig_fields = True
                        break
        except Exception:
            source_has_sig_fields = False

        compression_level = str(args.get("compression_level") or "lossless").lower()
        context = {
            "job_dir": str(job_dir),
            "source_path": str(source),
            "ocr_language": args.get("ocr_language", "eng"),
            "ocr_preprocess": args.get("ocr_preprocess"),
            "image_quality": int(args.get("image_quality", 92)),
            "save_options": {"garbage": 3, "deflate": True},
            "mutated": False,
            "layout_placements": [],
            "pre_edit_layouts": {},
            "protected_touches": [],
            "approved_edit_regions": {},
        }
        raw_sidecar = args.get("ocr_sidecar")
        if raw_sidecar:
            sidecar_path = sanitize_path(str(raw_sidecar), allowed_roots=[job_dir])
            if sidecar_path.is_file():
                try:
                    context["ocr_sidecar"] = load_ocr_sidecar(str(sidecar_path))
                except Exception as exc:
                    log(f"Ignoring unreadable OCR sidecar: {exc}", "WARN")
        if compression_level == "lossless":
            context["save_options"]["garbage"] = 3

        results = []
        outputs: list[str] = []
        absent_text: list[dict] = []
        present_text: list[dict] = []
        rotations: dict[str, int] = {}
        reconciliations: list[dict] = []
        touched_pages: set[int] = set()
        size_changed_pages: set[int] = set()
        structural_page_change = False

        total_ops = len(operations)
        for index, operation in enumerate(operations):
            op_id = operation.get("id") or f"operation-{index + 1:03d}"
            op_type = operation.get("type")
            emit_progress(index + 1, total_ops, f"Running {op_type} ({op_id})")
            try:
                result = execute_operation(doc, operation, context)
            except EngineError:
                raise
            except Exception as exc:  # unexpected engine error
                raise EngineError(f"Operation {op_id} failed: {exc}", "operation_failed",
                                  {"operation": op_id, "type": op_type}) from exc
            result["id"] = op_id
            results.append(result)
            outputs.extend(result.get("outputs") or [])

            affected = result.get("pages") or []
            if OPERATIONS.get(op_type, {}).get("mutates", False):
                touched_pages.update(affected)

            if op_type == "remove_text" and operation.get("target_text"):
                absent_text.append({
                    "text": operation["target_text"],
                    "pages": affected or operation.get("pages") or operation.get("page") or "all",
                })
            elif op_type == "replace_text":
                target = (operation.get("target_text") or "").strip()
                replacement = (operation.get("replacement_text") or "").strip()
                target_pages = affected or operation.get("pages") or operation.get("page") or "all"
                if target and not operation.get("bbox") and target.lower() not in replacement.lower():
                    absent_text.append({"text": target, "pages": target_pages})
                if replacement and affected:
                    present_text.append({"text": replacement, "pages": affected})
            elif op_type == "add_text" and operation.get("text"):
                present_text.append({"text": operation["text"], "pages": affected or "all"})
            elif op_type == "add_watermark" and operation.get("text"):
                present_text.append({"text": operation["text"], "pages": affected or "all"})
            elif op_type == "add_header_footer":
                if operation.get("header"):
                    present_text.append({"text": operation["header"], "pages": affected or "all"})
                if operation.get("footer"):
                    present_text.append({"text": operation["footer"], "pages": affected or "all"})
            elif op_type == "rotate_pages":
                resulting_rots = (result.get("details") or {}).get("resulting_rotations") or {}
                for page_key, new_angle in resulting_rots.items():
                    rotations[str(page_key)] = int(new_angle) % 360
                    page_num = int(page_key)
                    if 1 <= page_num <= doc.page_count:
                        original_sizes[str(page_num)] = (
                            round(doc[page_num - 1].rect.width, 2),
                            round(doc[page_num - 1].rect.height, 2),
                        )
            elif op_type == "crop_pages":
                size_changed_pages.update(affected)
            elif op_type in ("delete_pages", "reorder_pages"):
                structural_page_change = True
            elif op_type == "recalculate_totals":
                calc = (result.get("details") or {}).get("calculation")
                if isinstance(calc, dict):
                    reconciliations.append(calc)

        final_page_count = doc.page_count
        if output_path is None:
            output_path = job_dir / "modified.pdf"
        output_path.parent.mkdir(parents=True, exist_ok=True)

        metadata = dict(doc.metadata or {})
        metadata.setdefault("producer", "Aaira PDF Studio")
        metadata["modDate"] = time.strftime("D:%Y%m%d%H%M%SZ", time.gmtime())
        doc.set_metadata(metadata)

        if context.get("rewrote_images"):
            # Pixel redaction re-encodes affected images losslessly (PNG). Convert
            # only those back to high-quality JPEG so the file does not balloon.
            try:
                doc.rewrite_images(quality=int(args.get("image_quality", 92)),
                                   lossless=True, lossy=False)
            except Exception as exc:  # pragma: no cover - optional optimisation
                log(f"Image recompression skipped: {exc}", "WARN")

        temp_output = output_path.with_suffix(".tmp.pdf")
        doc.save(str(temp_output), **context["save_options"])
    finally:
        doc.close()

    os.replace(temp_output, output_path)

    pre_edit_rules = {
        str(pno): {
            "vertical_rules": layout.vertical_rules,
            "horizontal_rules": layout.horizontal_rules,
        }
        for pno, layout in (context.get("pre_edit_layouts") or {}).items()
    }
    localized_ops = {"remove_text", "replace_text", "add_text", "redact_region"}
    op_types = {op.get("type") for op in operations if OPERATIONS.get(op.get("type"), {}).get("mutates", False)}
    localized_edits_only = bool(op_types) and op_types <= localized_ops and not structural_page_change

    expected_validation: dict = {
        "page_count": final_page_count,
        "original_sha256": source_sha,
        "source_path": str(source),
        "source_signed": source_has_sig_fields,
        "source_has_signature_fields": source_has_sig_fields,
        "mutated": bool(context.get("mutated")),
        "ocr_language": args.get("ocr_language", "eng"),
        "absent_text": [
            {"text": item["text"], "pages": _pages_list(item["pages"], final_page_count)}
            for item in absent_text
        ],
        "present_text": [
            {"text": item["text"], "pages": _pages_list(item["pages"], final_page_count)}
            for item in present_text
        ],
        "rotations": {} if structural_page_change else rotations,
        "reconciliations": reconciliations,
        "layout_placements": context.get("layout_placements") or [],
        "pre_edit_rules": pre_edit_rules,
        "protected_touches": context.get("protected_touches") or [],
        "approved_edit_regions": {
            str(k): v for k, v in (context.get("approved_edit_regions") or {}).items()
        },
        "localized_edits_only": localized_edits_only,
        "touched_pages": sorted(touched_pages),
    }
    if not structural_page_change:
        expected_validation["page_sizes"] = {
            k: v for k, v in original_sizes.items() if int(k) not in size_changed_pages
        }
        expected_validation["unchanged_text_hashes"] = {
            k: v for k, v in original_text_hashes.items() if int(k) not in touched_pages
        }

    verify = validate_document(output_path, expected_validation)

    return {
        "output": str(output_path),
        "source_sha256": source_sha,
        "output_sha256": sha256_file(output_path),
        "output_size": os.path.getsize(output_path),
        "page_count": final_page_count,
        "operations": results,
        "verification": verify,
        "side_outputs": sorted(set(outputs)),
        "warnings": [item["message"] for item in results if item.get("status") == "warning"],
    }


def _pages_list(spec, page_count: int) -> list[int]:
    if spec in (None, "all"):
        return list(range(1, page_count + 1))
    try:
        return resolve_pages(spec, page_count)
    except Exception:
        return list(range(1, page_count + 1))


def _extract_tables(request: dict) -> dict:
    import pdfplumber

    path = sanitize_path(request["pdf"])
    args = request.get("args") or {}
    tables = []
    with pdfplumber.open(str(path)) as pdf:
        selection = resolve_pages(args.get("pages"), len(pdf.pages))
        for number in selection:
            page = pdf.pages[number - 1]
            for table_index, table in enumerate(page.extract_tables() or [], start=1):
                tables.append({
                    "page": number,
                    "table": table_index,
                    "rows": len(table),
                    "columns": max((len(row) for row in table), default=0),
                    "data": [[(cell or "").strip() for cell in row] for row in table],
                })
    return {"tables": tables, "count": len(tables)}


def _handle(request: dict) -> dict:
    command = request.get("command")
    args = request.get("args") or {}

    if command == "doctor":
        return _doctor()
    if command == "catalog":
        return catalog()
    if command == "validate_plan":
        plan = args.get("plan") or args
        page_count = args.get("page_count")
        return validate_plan_payload(plan, page_count=int(page_count) if page_count is not None else None,
                                     allow_paths=bool(args.get("allow_user_paths", False)))
    if command == "inspect":
        return inspect_document(
            sanitize_path(request["pdf"]),
            include_text=args.get("include_text", True),
            max_pages_text=args.get("max_pages_text", 40),
            max_pdf_bytes=int(args.get("max_pdf_bytes") or MAX_PDF_BYTES_DEFAULT),
            max_page_count=int(args.get("max_page_count") or MAX_PAGE_COUNT_DEFAULT),
            run_secondary=bool(args.get("run_secondary", True)),
        )
    if command == "extract_text":
        return text_pages(sanitize_path(request["pdf"]), args.get("pages"))
    if command == "extract_tables":
        return _extract_tables(request)
    if command == "ocr":
        path = sanitize_path(request["pdf"])
        doc = pymupdf.open(str(path))
        try:
            selection = resolve_pages(args.get("pages"), doc.page_count)
        finally:
            doc.close()
        pages = [
            ocr_page_text(number, str(path), dpi=int(args.get("dpi", 300)),
                          language=args.get("language", "eng"),
                          preprocess=args.get("preprocess"))
            for number in selection
        ]
        return {"pages": pages}
    if command == "locate":
        path = sanitize_path(request["pdf"])
        doc = pymupdf.open(str(path))
        try:
            page_number = int(args.get("page", 1))
            if page_number < 1 or page_number > doc.page_count:
                raise EngineError("Page out of range", "invalid_page")
            page = doc[page_number - 1]
            return locate_text(page, args.get("target_text", ""),
                               mode=args.get("match", "exact"),
                               padding=float(args.get("padding", 2.0)),
                               dpi=int(args.get("dpi", 300)),
                               language=args.get("language", "eng"),
                               preprocess=args.get("preprocess"))
        finally:
            doc.close()
    if command == "execute":
        return _execute(request)
    if command == "validate":
        return validate_document(sanitize_path(request["pdf"]), args.get("expected") or {})
    if command == "compare":
        return compare_documents(sanitize_path(args["original"]),
                                 sanitize_path(args["modified"]),
                                 dpi=int(args.get("dpi", 100)),
                                 preview_dir=args.get("preview_dir"))
    if command == "render":
        return render_pages(sanitize_path(request["pdf"]), args.get("pages"),
                            dpi=int(args.get("dpi", 110)), output_dir=args.get("output_dir"))
    if command == "calc":
        from calculations import amount_in_words, calculate_document, format_indian, format_international

        mode = args.get("mode")
        if mode == "words":
            return {"words": amount_in_words(args.get("amount", 0),
                                             args.get("currency", "INR"),
                                             system=args.get("system"))}
        if mode == "format":
            if args.get("system") == "international":
                return {"formatted": format_international(args.get("amount", 0))}
            return {"formatted": format_indian(args.get("amount", 0))}
        try:
            return calculate_document(args)
        except ValueError as exc:
            raise EngineError(str(exc), "invalid_calculation") from exc
    raise EngineError(f"Unknown command: {command!r}", "unknown_command")


def main() -> int:
    started = time.perf_counter()
    try:
        request = read_request()
        data = _handle(request)
        payload = {
            "ok": True,
            "command": request.get("command"),
            "data": data,
            "error": None,
            "duration_ms": round((time.perf_counter() - started) * 1000, 1),
        }
        write_json_response(payload)
        return 0
    except EngineError as exc:
        write_json_response({
            "ok": False, "command": None, "data": None,
            "error": {"code": exc.code, "message": exc.message, "details": exc.details},
            "duration_ms": round((time.perf_counter() - started) * 1000, 1),
        })
        return 2
    except Exception as exc:  # pragma: no cover - unexpected
        log(traceback.format_exc(), "ERROR")
        write_json_response({
            "ok": False, "command": None, "data": None,
            "error": {"code": "internal_error", "message": str(exc), "details": {}},
            "duration_ms": round((time.perf_counter() - started) * 1000, 1),
        })
        return 3


if __name__ == "__main__":
    sys.exit(main())
