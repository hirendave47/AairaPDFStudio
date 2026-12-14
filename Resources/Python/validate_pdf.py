"""Structural and content validation of generated PDFs."""

from __future__ import annotations

import os
import time
from pathlib import Path

import pymupdf

from common import find_tool, normalize_whitespace, run_tool, sha256_file
from ocr_engine import ocr_available, ocr_page_lines


def _check(checks: list, check_id: str, name: str, status: str, detail: str = "") -> None:
    checks.append({"id": check_id, "name": name, "status": status, "detail": detail})


def _pdfinfo(path: str) -> tuple[dict, int | None]:
    tool = find_tool("pdfinfo")
    if not tool:
        return {}, None
    proc = run_tool([tool, path], timeout=60)
    info = {}
    for line in proc["stdout"].splitlines():
        if ":" in line:
            key, _, value = line.partition(":")
            info[key.strip().lower()] = value.strip()
    return info, proc["exit_code"]


def validate_document(path: str | Path, expected: dict | None = None) -> dict:
    started = time.perf_counter()
    path_str = str(path)
    expected = expected or {}
    checks: list[dict] = []

    if not os.path.isfile(path_str):
        _check(checks, "exists", "Output file exists", "fail", "File not found")
        return _finish("failed", path_str, None, None, 0, checks, {}, expected, started)

    size = os.path.getsize(path_str)
    _check(checks, "exists", "Output file exists", "pass", f"{size} bytes")
    if size < 512:
        _check(checks, "size", "Output is a plausible PDF", "warn", f"Only {size} bytes")

    qpdf = find_tool("qpdf")
    if qpdf:
        proc = run_tool([qpdf, "--check", path_str], timeout=120)
        if proc["exit_code"] == 0:
            _check(checks, "qpdf", "QPDF structural check", "pass", "No syntax errors")
        else:
            detail = (proc["stdout"] + proc["stderr"]).strip()[-1500:]
            status = "warn" if "operation succeeded with warnings" in detail.lower() else "fail"
            _check(checks, "qpdf", "QPDF structural check", status, detail)
    else:
        _check(checks, "qpdf", "QPDF structural check", "warn", "qpdf not installed")

    try:
        doc = pymupdf.open(path_str)
    except Exception as exc:  # pragma: no cover - defensive
        _check(checks, "open", "PDF opens with PyMuPDF", "fail", str(exc))
        return _finish("failed", path_str, None, None, size, checks, {}, expected, started)

    try:
        page_count = doc.page_count
        _check(checks, "open", "PDF opens with PyMuPDF", "pass", f"{page_count} page(s)")
        if doc.needs_pass:
            _check(checks, "encrypted", "Document is not unexpectedly encrypted", "fail",
                   "Output requires a password")

        pdfinfo, pdfinfo_code = _pdfinfo(path_str)
        if pdfinfo_code is not None:
            if pdfinfo_code != 0:
                _check(checks, "pdfinfo", "Poppler pdfinfo parses output", "fail",
                       f"pdfinfo exited with status {pdfinfo_code}")
            elif pdfinfo.get("pages", "").isdigit() and int(pdfinfo["pages"]) != page_count:
                _check(checks, "pdfinfo", "Poppler pdfinfo agrees on page count", "fail",
                       f"pdfinfo={pdfinfo['pages']}, PyMuPDF={page_count}")
            elif pdfinfo:
                _check(checks, "pdfinfo", "Poppler pdfinfo parses output", "pass",
                       f"{pdfinfo.get('pages', '?')} pages, {pdfinfo.get('page size', '?')}")
        else:
            _check(checks, "pdfinfo", "Poppler pdfinfo parses output", "warn", "pdfinfo not installed")

        expected_pages = expected.get("page_count")
        if expected_pages is not None:
            status = "pass" if page_count == int(expected_pages) else "fail"
            _check(checks, "page_count", "Page count matches expectation", status,
                   f"expected {expected_pages}, found {page_count}")

        expected_sizes = expected.get("page_sizes") or {}
        if expected_sizes:
            mismatches = []
            for key, dims in expected_sizes.items():
                number = int(key)
                if 1 <= number <= page_count and len(dims) == 2:
                    page = doc[number - 1]
                    ew, eh = float(dims[0]), float(dims[1])
                    if abs(page.rect.width - ew) >= 2.0 or abs(page.rect.height - eh) >= 2.0:
                        mismatches.append(f"p{number}: {page.rect.width:.1f}x{page.rect.height:.1f} vs {ew:.1f}x{eh:.1f}")
            _check(checks, "page_sizes", "Page dimensions preserved",
                   "pass" if not mismatches else "warn",
                   f"All {len(expected_sizes)} checked page(s) match" if not mismatches else "; ".join(mismatches[:5]))
        elif expected.get("page_size") and page_count > 0:
            width, height = float(expected["page_size"][0]), float(expected["page_size"][1])
            mismatches = [
                p for p in range(1, page_count + 1)
                if abs(doc[p - 1].rect.width - width) >= 2.0 or abs(doc[p - 1].rect.height - height) >= 2.0
            ]
            _check(checks, "page_size", "Page dimensions preserved",
                   "pass" if not mismatches else "warn",
                   f"{width:.1f}x{height:.1f} pt" if not mismatches else f"Differs on pages {mismatches[:5]}")

        ocr_language = str(expected.get("ocr_language") or "eng")
        for spec in expected.get("absent_text", []) or []:
            text = spec.get("text", "")
            pages = spec.get("pages") or list(range(1, page_count + 1))
            offenders = []
            unverified = []
            needle = normalize_whitespace(text).lower()
            for number in pages:
                if number < 1 or number > page_count:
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
                    lines = ocr_page_lines(page, dpi=200, language=ocr_language)
                except Exception as exc:
                    unverified.append(f"page {number}: OCR error ({exc})")
                    continue
                found_ocr = any(needle in normalize_whitespace(line["text"]).lower() for line in lines)
                if found_ocr:
                    offenders.append(number)
                elif not lines and not has_text_layer:
                    unverified.append(f"page {number}: OCR returned no text")
            if offenders:
                _check(checks, f"absent:{text[:24]}", f'Text permanently removed: “{text}”',
                       "fail", f"Still detectable on pages {offenders}")
            elif unverified:
                _check(checks, f"absent:{text[:24]}", f'Text permanently removed: “{text}”',
                       "warn", "Could not confirm removal — " + "; ".join(unverified[:4]))
            else:
                _check(checks, f"absent:{text[:24]}", f'Text permanently removed: “{text}”',
                       "pass", "No occurrence found")

        for spec in expected.get("present_text", []) or []:
            text = (spec.get("text") or "").strip()
            if not text:
                continue
            pages = spec.get("pages") or list(range(1, page_count + 1))
            missing = []
            for number in pages:
                if number < 1 or number > page_count:
                    continue
                page = doc[number - 1]
                if not page.search_for(text):
                    hay = normalize_whitespace(page.get_text("text")).lower()
                    if normalize_whitespace(text).lower() not in hay:
                        missing.append(number)
            _check(checks, f"present:{text[:24]}", f'Text present: “{text[:40]}”',
                   "pass" if not missing else "warn",
                   "Found on all target pages" if not missing else f"Not found on pages {missing}")

        expected_rotations = expected.get("rotations") or {}
        for page_number, angle in expected_rotations.items():
            number = int(page_number)
            if 1 <= number <= page_count:
                actual = doc[number - 1].rotation
                _check(checks, f"rotation:{number}", f"Page {number} rotation",
                       "pass" if actual == (int(angle) % 360) else "fail",
                       f"expected {int(angle) % 360}°, found {actual}°")

        unchanged_hashes = expected.get("unchanged_text_hashes") or {}
        if unchanged_hashes:
            import hashlib
            altered = []
            for page_key, digest in unchanged_hashes.items():
                number = int(page_key)
                if 1 <= number <= page_count:
                    actual_digest = hashlib.sha256(doc[number - 1].get_text("text").encode("utf-8")).hexdigest()
                    if actual_digest != digest:
                        altered.append(number)
            _check(checks, "unchanged_text", "Unaffected pages retain text",
                   "pass" if not altered else "warn",
                   f"{len(unchanged_hashes)} unaffected page(s) match" if not altered else f"Text changed on pages {altered}")

        reconciliations = expected.get("reconciliations") or []
        for idx, rec in enumerate(reconciliations, start=1):
            ok = bool(rec.get("reconciles"))
            _check(checks, f"calc:{idx}", f"Financial reconciliation #{idx}",
                   "pass" if ok else "fail",
                   f"Grand total {rec.get('grand_total_formatted', rec.get('grand_total'))} {rec.get('currency', '')}".strip())

        if expected.get("originally_signed") and expected.get("mutated"):
            _check(checks, "authorization", "Digital signature status", "warn",
                   "Source PDF was digitally signed; this modified copy invalidates the original signature and requires fresh authorisation.")

        # Every page must render without errors and have valid font table reads.
        render_errors = []
        font_errors = []
        for number in range(1, page_count + 1):
            page = doc[number - 1]
            try:
                pix = page.get_pixmap(dpi=48)
                if pix.width == 0 or pix.height == 0:
                    render_errors.append(number)
            except Exception:
                render_errors.append(number)
            try:
                page.get_fonts()
            except Exception:
                font_errors.append(number)
        _check(checks, "render", "All pages render without errors",
               "pass" if not render_errors else "fail",
               "All pages rendered" if not render_errors else f"Failed pages: {render_errors}")
        if font_errors:
            _check(checks, "fonts", "Page font tables readable", "warn",
                   f"Font lookup errors on pages: {font_errors}")

        expected_order = expected.get("page_order")
        if expected_order:
            _check(checks, "page_order", "Page order recorded", "pass", str(expected_order))
    finally:
        doc.close()

    digest = sha256_file(path_str)
    return _finish(_overall(checks), path_str, page_count, digest, size, checks, pdfinfo, expected, started)


def _finish(status: str, path: str, page_count: int | None, digest: str | None,
            size: int, checks: list[dict], pdfinfo: dict, expected: dict, started: float) -> dict:
    result = {
        "status": status,
        "path": path,
        "page_count": page_count,
        "sha256": digest,
        "file_size": size,
        "passed_count": sum(1 for c in checks if c["status"] == "pass"),
        "warning_count": sum(1 for c in checks if c["status"] == "warn"),
        "failed_count": sum(1 for c in checks if c["status"] == "fail"),
        "duration_ms": round((time.perf_counter() - started) * 1000.0, 1),
        "checks": checks,
        "pdfinfo": pdfinfo,
    }
    if expected.get("original_sha256"):
        result["original_sha256"] = expected["original_sha256"]
    return result


def _overall(checks: list[dict]) -> str:
    if any(check["status"] == "fail" for check in checks):
        return "failed"
    if any(check["status"] == "warn" for check in checks):
        return "warning"
    return "passed"
