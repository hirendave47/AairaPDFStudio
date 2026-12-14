"""Entry point of the Aaira PDF Studio Python engine.

Protocol: one JSON request on stdin (or ``--request <file>``) and exactly one
JSON response on stdout. Diagnostics go to stderr. All paths are absolute and
must live inside the job workspace created by the Swift application.
"""

from __future__ import annotations

import json
import os
import shutil
import sys
import time
import traceback
from pathlib import Path

import pymupdf

from common import (EngineError, find_tool, log, normalize_whitespace, resolve_pages,
                    sanitize_path, sha256_file, write_json_response)
from compare_pdf import compare_documents, render_pages
from inspect_pdf import inspect_document, text_pages
from ocr_engine import locate_text, ocr_available, ocr_page_text
from operations import catalog, execute_operation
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
                flag = "-version" if name in ("gs", "magick") else "--version"
                import subprocess
                proc = subprocess.run([path, flag], capture_output=True, timeout=20)
                text = (proc.stdout or b"").decode("utf-8", "replace")
                version = text.splitlines()[0].strip() if text.strip() else None
            except Exception:
                version = None
        tools[name] = {"available": bool(path), "path": path, "version": version}
    packages = {}
    for module in ("pymupdf", "pikepdf", "pypdf", "pdfplumber", "PIL", "numpy",
                   "reportlab", "pydantic", "jsonschema", "num2words", "fontTools"):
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
        raise EngineError(f"Source PDF not found: {source}", "file_not_found")
    output = request.get("output")
    output_path = sanitize_path(output) if output else None
    if output_path and output_path == source:
        raise EngineError("Refusing to overwrite the original PDF", "invalid_output")

    args = request.get("args") or {}
    operations = args.get("operations") or []
    if not operations:
        raise EngineError("No operations supplied", "invalid_operation")
    job_dir = args.get("job_dir") or str(source.parent / "workspace")
    os.makedirs(job_dir, exist_ok=True)

    doc = pymupdf.open(source)
    if doc.needs_pass:
        raise EngineError("Cannot modify an encrypted PDF", "encrypted_document")

    context = {
        "job_dir": job_dir,
        "source_path": str(source),
        "ocr_language": args.get("ocr_language", "eng"),
        "save_options": {"garbage": 3, "deflate": True},
    }

    results = []
    outputs = []
    expected = {"page_count": doc.page_count}
    absent_text = []
    present_text = []
    rotations = {}

    for index, operation in enumerate(operations):
        op_id = operation.get("id") or f"operation-{index + 1:03d}"
        try:
            result = execute_operation(doc, operation, context)
        except EngineError:
            raise
        except Exception as exc:  # unexpected engine error
            raise EngineError(f"Operation {op_id} failed: {exc}", "operation_failed",
                              {"operation": op_id, "type": operation.get("type")}) from exc
        result["id"] = op_id
        results.append(result)
        outputs.extend(result.get("outputs", []))

        op_type = operation.get("type")
        if op_type == "remove_text" and operation.get("target_text"):
            absent_text.append({
                "text": operation["target_text"],
                "pages": result.get("pages") or operation.get("pages") or "all",
            })
        if op_type in ("add_page_numbers", "add_watermark", "add_header_footer"):
            if op_type == "add_watermark" and operation.get("text"):
                present_text.append({"text": operation["text"],
                                     "pages": result.get("pages") or "all"})
        if op_type == "rotate_pages":
            angle = int(operation.get("angle", 90)) % 360
            pages = result.get("pages") or []
            for page in pages:
                rotations[str(page)] = angle
        if op_type == "delete_pages":
            expected["page_count"] = doc.page_count
        if op_type in ("extract_pages", "split_document", "merge_documents"):
            outputs = outputs + result.get("outputs", [])

    expected.update({"absent_text": absent_text, "present_text": present_text,
                     "rotations": rotations, "expected_pages": doc.page_count})

    if output_path is None:
        output_path = Path(job_dir) / "modified.pdf"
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
    try:
        doc.save(str(temp_output), **context["save_options"])
    finally:
        doc.close()
    os.replace(temp_output, output_path)

    verify = validate_document(str(output_path), {
        "page_count": expected["page_count"],
        "absent_text": [{"text": item["text"],
                         "pages": _pages_list(item["pages"], expected["page_count"])}
                        for item in absent_text],
    })

    return {
        "output": str(output_path),
        "output_sha256": sha256_file(str(output_path)),
        "output_size": os.path.getsize(output_path),
        "page_count": expected["page_count"],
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
    if command == "inspect":
        return inspect_document(sanitize_path(request["pdf"]),
                                include_text=args.get("include_text", True),
                                max_pages_text=args.get("max_pages_text", 40))
    if command == "extract_text":
        return text_pages(sanitize_path(request["pdf"]), args.get("pages"))
    if command == "extract_tables":
        return _extract_tables(request)
    if command == "ocr":
        path = sanitize_path(request["pdf"])
        doc = pymupdf.open(path)
        selection = resolve_pages(args.get("pages"), doc.page_count)
        doc.close()
        pages = [ocr_page_text(number, str(path), dpi=args.get("dpi", 300),
                               language=args.get("language", "eng"))
                 for number in selection]
        return {"pages": pages}
    if command == "locate":
        path = sanitize_path(request["pdf"])
        doc = pymupdf.open(path)
        page_number = int(args.get("page", 1))
        if page_number < 1 or page_number > doc.page_count:
            raise EngineError("Page out of range", "invalid_page")
        page = doc[page_number - 1]
        found = locate_text(page, args.get("target_text", ""),
                            mode=args.get("match", "exact"),
                            padding=float(args.get("padding", 2.0)))
        doc.close()
        return found
    if command == "execute":
        return _execute(request)
    if command == "validate":
        return validate_document(sanitize_path(request["pdf"]), args.get("expected") or {})
    if command == "compare":
        return compare_documents(sanitize_path(args["original"]),
                                 sanitize_path(args["modified"]),
                                 dpi=args.get("dpi", 100),
                                 preview_dir=args.get("preview_dir"))
    if command == "render":
        return render_pages(sanitize_path(request["pdf"]), args.get("pages"),
                            dpi=args.get("dpi", 110), output_dir=args.get("output_dir"))
    if command == "calc":
        from calculations import amount_in_words, calculate_document, format_indian

        if args.get("mode") == "words":
            return {"words": amount_in_words(args.get("amount", 0),
                                             args.get("currency", "INR"))}
        if args.get("mode") == "format":
            return {"formatted": format_indian(args.get("amount", 0))}
        return calculate_document(args)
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
