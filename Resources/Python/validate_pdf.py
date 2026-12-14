"""Structural and content validation of generated PDFs."""

from __future__ import annotations

import os
import re

import pymupdf

from common import find_tool, run_tool, sha256_file
from ocr_engine import ocr_available, ocr_page_lines


def _check(checks: list, check_id: str, name: str, status: str, detail: str = "") -> None:
    checks.append({"id": check_id, "name": name, "status": status, "detail": detail})


def _pdfinfo(path: str) -> dict:
    tool = find_tool("pdfinfo")
    if not tool:
        return {}
    proc = run_tool([tool, path], timeout=60)
    info = {}
    for line in proc["stdout"].splitlines():
        if ":" in line:
            key, _, value = line.partition(":")
            info[key.strip().lower()] = value.strip()
    return info


def validate_document(path: str, expected: dict | None = None) -> dict:
    expected = expected or {}
    checks: list[dict] = []

    if not os.path.isfile(path):
        return {"status": "failed", "checks": [{
            "id": "exists", "name": "Output file exists", "status": "fail",
            "detail": f"Missing file: {path}"}]}

    size = os.path.getsize(path)
    _check(checks, "exists", "Output file exists", "pass", f"{size} bytes")
    if size < 1024:
        _check(checks, "size", "Output is a plausible PDF", "warn", f"Only {size} bytes")

    qpdf = find_tool("qpdf")
    if qpdf:
        proc = run_tool([qpdf, "--check", path], timeout=120)
        if proc["exit_code"] == 0:
            _check(checks, "qpdf", "QPDF structural check", "pass", "No syntax errors")
        else:
            detail = (proc["stdout"] + proc["stderr"]).strip()[-1500:]
            status = "warn" if "operation succeeded with warnings" in detail.lower() else "fail"
            _check(checks, "qpdf", "QPDF structural check", status, detail)
    else:
        _check(checks, "qpdf", "QPDF structural check", "warn", "qpdf not installed")

    try:
        doc = pymupdf.open(path)
    except Exception as exc:  # pragma: no cover - defensive
        _check(checks, "open", "PDF opens with PyMuPDF", "fail", str(exc))
        return {"status": "failed", "checks": checks}

    _check(checks, "open", "PDF opens with PyMuPDF", "pass", f"{doc.page_count} page(s)")
    if doc.needs_pass:
        _check(checks, "encrypted", "Document is not unexpectedly encrypted", "fail",
               "Output requires a password")

    pdfinfo = _pdfinfo(path)
    if pdfinfo:
        _check(checks, "pdfinfo", "Poppler pdfinfo parses output", "pass",
               f"{pdfinfo.get('pages', '?')} pages, {pdfinfo.get('page size', '?')}")

    expected_pages = expected.get("page_count")
    if expected_pages is not None:
        status = "pass" if doc.page_count == int(expected_pages) else "fail"
        _check(checks, "page_count", "Page count matches expectation", status,
               f"expected {expected_pages}, found {doc.page_count}")

    expected_size = expected.get("page_size")
    if expected_size:
        width, height = float(expected_size[0]), float(expected_size[1])
        page = doc[0]
        matches = abs(page.rect.width - width) < 2 and abs(page.rect.height - height) < 2
        _check(checks, "page_size", "Page dimensions preserved", "pass" if matches else "warn",
               f"{page.rect.width:.1f}x{page.rect.height:.1f} pt")

    for spec in expected.get("absent_text", []) or []:
        text = spec.get("text", "")
        pages = spec.get("pages") or list(range(1, doc.page_count + 1))
        offenders = []
        unverified = []
        needle = " ".join(text.lower().split())
        for number in pages:
            if number < 1 or number > doc.page_count:
                continue
            page = doc[number - 1]
            if page.search_for(text):
                offenders.append(number)
                continue
            has_text_layer = bool(page.get_text("text").strip())
            if not ocr_available():
                if not has_text_layer:
                    unverified.append(f"page {number}: Tesseract unavailable")
                continue
            try:
                lines = ocr_page_lines(page, dpi=200)
            except Exception as exc:
                unverified.append(f"page {number}: OCR error ({exc})")
                continue
            found_ocr = any(needle in " ".join(line["text"].lower().split())
                            for line in lines)
            if found_ocr:
                offenders.append(number)
            elif not lines and not has_text_layer:
                # An image page with no recognised text cannot be verified.
                unverified.append(f"page {number}: OCR returned no text")
        if offenders:
            _check(checks, f"absent:{text[:24]}", f'Text permanently removed: “{text}”',
                   "fail", f"Still detectible on pages {offenders}")
        elif unverified:
            _check(checks, f"absent:{text[:24]}", f'Text permanently removed: “{text}”',
                   "warn", "Could not confirm removal — " + "; ".join(unverified[:4]))
        else:
            _check(checks, f"absent:{text[:24]}", f'Text permanently removed: “{text}”',
                   "pass", "No occurrence found")

    for spec in expected.get("present_text", []) or []:
        text = spec.get("text", "")
        pages = spec.get("pages") or list(range(1, doc.page_count + 1))
        missing = []
        for number in pages:
            if number < 1 or number > doc.page_count:
                continue
            page = doc[number - 1]
            if not page.search_for(text):
                missing.append(number)
        status = "pass" if not missing else "warn"
        _check(checks, f"present:{text[:24]}", f'Text present: “{text}”', status,
               "Found on all target pages" if not missing else f"Not found on pages {missing}")

    expected_rotations = expected.get("rotations") or {}
    for page_number, angle in expected_rotations.items():
        number = int(page_number)
        if 1 <= number <= doc.page_count:
            actual = doc[number - 1].rotation
            _check(checks, f"rotation:{number}", f"Page {number} rotation",
                   "pass" if actual == int(angle) else "fail",
                   f"expected {angle}°, found {actual}°")

    expected_order = expected.get("page_order")
    if expected_order:
        _check(checks, "page_order", "Page order recorded", "pass", str(expected_order))

    # Every page must render without errors.
    render_errors = []
    for number in range(1, doc.page_count + 1):
        try:
            pix = doc[number - 1].get_pixmap(dpi=48)
            if pix.width == 0 or pix.height == 0:
                render_errors.append(number)
        except Exception:
            render_errors.append(number)
    _check(checks, "render", "All pages render without errors",
           "pass" if not render_errors else "fail",
           "All pages rendered" if not render_errors else f"Failed pages: {render_errors}")

    result = {
        "status": _overall(checks),
        "path": path,
        "page_count": doc.page_count,
        "sha256": sha256_file(path),
        "file_size": size,
        "checks": checks,
        "pdfinfo": pdfinfo,
    }
    doc.close()
    return result


def _overall(checks: list[dict]) -> str:
    if any(check["status"] == "fail" for check in checks):
        return "failed"
    if any(check["status"] == "warn" for check in checks):
        return "warning"
    return "passed"
