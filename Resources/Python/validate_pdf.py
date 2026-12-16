"""Categorized structural, semantic, typography, layout, financial, and integrity validation."""

from __future__ import annotations

import hashlib
import os
import time
from decimal import Decimal
from pathlib import Path

import numpy as np
import pymupdf

from calculations import amount_in_words, money
from common import find_tool, normalize_whitespace, run_tool, sha256_file
from layout_engine import detect_vector_rules
from ocr_engine import ocr_available, ocr_page_lines

VALIDATION_CATEGORIES = (
    "structural",
    "semantic",
    "typography",
    "layout",
    "financial",
    "integrity",
)


def _check(
    checks: list[dict],
    check_id: str,
    name: str,
    category: str,
    status: str,
    detail: str = "",
    affected_pages: list[int] | None = None,
) -> None:
    severity = "critical" if status == "fail" else ("warning" if status == "warn" else "info")
    pages = sorted({int(p) for p in (affected_pages or []) if int(p) > 0})
    checks.append({
        "id": check_id,
        "name": name,
        "category": category,
        "severity": severity,
        "status": status,
        "detail": detail,
        "affected_pages": pages,
    })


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


def _verify_poppler_render(path: str, pages: list[int]) -> tuple[bool, str, list[int]]:
    """Independently render sampled pages using Poppler pdftoppm when installed."""
    tool = find_tool("pdftoppm")
    if not tool:
        return True, "pdftoppm not installed (skipped)", []
    import tempfile

    failed_pages: list[int] = []
    with tempfile.TemporaryDirectory(prefix="aaira-poppler-") as tmp:
        for pno in pages[:4]:
            prefix = os.path.join(tmp, f"p{pno}")
            proc = run_tool([tool, "-png", "-r", "72", "-f", str(pno), "-l", str(pno), path, prefix], timeout=45)
            if proc["exit_code"] != 0:
                failed_pages.append(pno)
    if failed_pages:
        return False, f"pdftoppm failed on page(s) {failed_pages}", failed_pages
    return True, f"Poppler pdftoppm rendered {min(4, len(pages))} page(s)", []


def _check_overlapping_spans(doc: pymupdf.Document, pages_to_check: list[int]) -> list[str]:
    """Detect non-rotated text spans that collide/overlap on a page."""
    collisions: list[str] = []
    for number in pages_to_check:
        page = doc[number - 1]
        try:
            page_dict = page.get_text("dict")
        except Exception:
            continue
        spans: list[tuple[pymupdf.Rect, str, int, int]] = []
        for b_idx, block in enumerate(page_dict.get("blocks", [])):
            if block.get("type") != 0:
                continue
            for l_idx, line in enumerate(block.get("lines", [])):
                direction = line.get("dir", (1.0, 0.0))
                # Skip rotated watermarks / vertical labels.
                if abs(direction[0] - 1.0) > 0.15 or abs(direction[1]) > 0.15:
                    continue
                for span in line.get("spans", []):
                    txt = (span.get("text") or "").strip()
                    size = float(span.get("size") or 0.0)
                    if not txt or size > 36.0:
                        continue
                    r = pymupdf.Rect(span.get("bbox", [0, 0, 0, 0]))
                    # Shrink vertically by 18% to avoid flagging tight line-spacing ascender/descender touch.
                    tight = pymupdf.Rect(r.x0 + 0.5, r.y0 + r.height * 0.18, r.x1 - 0.5, r.y1 - r.height * 0.18)
                    if tight.width >= 4.0 and tight.height >= 3.0:
                        spans.append((tight, txt, b_idx, l_idx))
        for i in range(len(spans)):
            r1, t1, b1, l1 = spans[i]
            a1 = r1.width * r1.height
            for j in range(i + 1, len(spans)):
                r2, t2, b2, l2 = spans[j]
                if b1 == b2 and l1 == l2:
                    continue
                if not r1.intersects(r2):
                    continue
                inter = r1 & r2
                inter_area = inter.width * inter.height
                min_area = min(a1, r2.width * r2.height)
                if min_area > 0 and (inter_area / min_area) >= 0.30 and inter.width >= 3.0 and inter.height >= 3.0:
                    collisions.append(f"p{number}: '{t1[:20]}' overlaps '{t2[:20]}'")
                    if len(collisions) >= 6:
                        return collisions
    return collisions


def _check_unexpected_pixel_changes(
    source_path: str,
    modified_doc: pymupdf.Document,
    approved_regions: dict[str, list[list[float]]],
    touched_pages: list[int],
) -> tuple[list[str], list[int]]:
    """Verify localized edits did not alter pixels outside approved edit regions."""
    if not source_path or not os.path.isfile(source_path):
        return [], []
    src = pymupdf.open(source_path)
    issues: list[str] = []
    bad_pages: list[int] = []
    dpi = 96
    scale = dpi / 72.0
    try:
        for pno in touched_pages:
            if pno < 1 or pno > src.page_count or pno > modified_doc.page_count:
                continue
            regions = approved_regions.get(str(pno)) or approved_regions.get(pno) or []  # type: ignore[arg-type]
            if not regions:
                continue
            a_pix = src[pno - 1].get_pixmap(dpi=dpi, colorspace=pymupdf.csRGB, alpha=False)
            b_pix = modified_doc[pno - 1].get_pixmap(dpi=dpi, colorspace=pymupdf.csRGB, alpha=False)
            if a_pix.width != b_pix.width or a_pix.height != b_pix.height:
                continue
            a = np.frombuffer(a_pix.samples, dtype=np.uint8).reshape(a_pix.height, a_pix.width, 3)
            b = np.frombuffer(b_pix.samples, dtype=np.uint8).reshape(b_pix.height, b_pix.width, 3)
            diff = np.abs(a.astype(np.int16) - b.astype(np.int16)).max(axis=2) > 28

            allowed_mask = np.zeros(diff.shape, dtype=bool)
            pad_px = int(round(8.0 * scale))
            for rect in regions:
                if len(rect) != 4:
                    continue
                x0 = max(0, int(rect[0] * scale) - pad_px)
                y0 = max(0, int(rect[1] * scale) - pad_px)
                x1 = min(diff.shape[1], int(rect[2] * scale) + pad_px)
                y1 = min(diff.shape[0], int(rect[3] * scale) + pad_px)
                if x1 > x0 and y1 > y0:
                    allowed_mask[y0:y1, x0:x1] = True

            outside = diff & (~allowed_mask)
            outside_ratio = float(outside.sum()) / float(diff.size or 1)
            if outside_ratio > 0.008:
                issues.append(f"p{pno}: {outside_ratio * 100:.2f}% pixels changed outside approved regions")
                bad_pages.append(pno)
    finally:
        src.close()
    return issues, bad_pages


def _check_scanned_border_damage(
    doc: pymupdf.Document,
    pre_edit_rules: dict[str, dict],
    placements: list[dict],
) -> tuple[list[str], list[int]]:
    """Check that vertical/horizontal table borders around edited cells remain intact."""
    issues: list[str] = []
    bad_pages: list[int] = []
    if not pre_edit_rules or not placements:
        return issues, bad_pages
    dpi = 144
    scale = dpi / 72.0

    by_page: dict[int, list[dict]] = {}
    for pl in placements:
        by_page.setdefault(int(pl.get("page", 0)), []).append(pl)

    for pno, page_pls in by_page.items():
        if pno < 1 or pno > doc.page_count:
            continue
        rules = pre_edit_rules.get(str(pno)) or pre_edit_rules.get(pno) or {}  # type: ignore[arg-type]
        v_rules = rules.get("vertical_rules") or []
        if not v_rules:
            continue
        pix = doc[pno - 1].get_pixmap(dpi=dpi, colorspace=pymupdf.csGRAY, alpha=False)
        gray = np.frombuffer(pix.samples, dtype=np.uint8).reshape(pix.height, pix.width)
        for pl in page_pls:
            cb = pl.get("container_bounds") or []
            db = pl.get("draw_box") or []
            if len(cb) != 4 or len(db) != 4:
                continue
            # Check if draw_box crossed a vertical rule.
            for vx in v_rules:
                if cb[0] <= vx <= cb[2]:
                    continue
                if db[0] < vx - 2.0 < db[2] or db[0] < vx + 2.0 < db[2]:
                    issues.append(f"p{pno}: '{str(pl.get('text', ''))[:18]}' crossed vertical border at x={vx:.1f}")
                    bad_pages.append(pno)
            # Check vertical border continuity right along container left/right edge.
            y0_px = max(0, int(cb[1] * scale))
            y1_px = min(pix.height, int(cb[3] * scale))
            if y1_px - y0_px >= 6:
                for edge_x in (cb[0], cb[2]):
                    if any(abs(vx - edge_x) <= 2.5 for vx in v_rules):
                        x_px = min(pix.width - 2, max(1, int(round(edge_x * scale))))
                        strip = gray[y0_px:y1_px, x_px - 1:x_px + 2]
                        dark_rows = (strip.min(axis=1) < 170).sum()
                        if dark_rows < (y1_px - y0_px) * 0.35:
                            issues.append(f"p{pno}: table border segment near x={edge_x:.1f} damaged")
                            bad_pages.append(pno)
    return issues[:6], sorted(set(bad_pages))


def validate_document(path: str | Path, expected: dict | None = None) -> dict:
    started = time.perf_counter()
    path_str = str(path)
    expected = expected or {}
    checks: list[dict] = []

    if not os.path.isfile(path_str):
        _check(checks, "exists", "Output file exists", "structural", "fail", "File not found")
        return _finish("failed", path_str, None, None, 0, checks, {}, expected, started)

    size = os.path.getsize(path_str)
    _check(checks, "exists", "Output file exists", "structural", "pass", f"{size} bytes")
    if size < 512:
        _check(checks, "size", "Output is a plausible PDF", "structural", "warn", f"Only {size} bytes")

    qpdf = find_tool("qpdf")
    if qpdf:
        proc = run_tool([qpdf, "--check", path_str], timeout=120)
        if proc["exit_code"] == 0:
            _check(checks, "qpdf", "QPDF structural check", "structural", "pass", "No syntax errors")
        else:
            detail = (proc["stdout"] + proc["stderr"]).strip()[-1500:]
            status = "warn" if "operation succeeded with warnings" in detail.lower() else "fail"
            _check(checks, "qpdf", "QPDF structural check", "structural", status, detail)
    else:
        _check(checks, "qpdf", "QPDF structural check", "structural", "warn", "qpdf not installed")

    try:
        doc = pymupdf.open(path_str)
    except Exception as exc:  # pragma: no cover - defensive
        _check(checks, "open", "PDF opens with PyMuPDF", "structural", "fail", str(exc))
        return _finish("failed", path_str, None, None, size, checks, {}, expected, started)

    try:
        page_count = doc.page_count
        _check(checks, "open", "PDF opens with PyMuPDF", "structural", "pass", f"{page_count} page(s)")
        if doc.needs_pass:
            _check(checks, "encrypted", "Document is not unexpectedly encrypted", "structural", "fail",
                   "Output requires a password")

        pdfinfo, pdfinfo_code = _pdfinfo(path_str)
        if pdfinfo_code is not None:
            if pdfinfo_code != 0:
                _check(checks, "pdfinfo", "Poppler pdfinfo parses output", "structural", "fail",
                       f"pdfinfo exited with status {pdfinfo_code}")
            elif pdfinfo.get("pages", "").isdigit() and int(pdfinfo["pages"]) != page_count:
                _check(checks, "pdfinfo", "Poppler pdfinfo agrees on page count", "structural", "fail",
                       f"pdfinfo={pdfinfo['pages']}, PyMuPDF={page_count}")
            elif pdfinfo:
                _check(checks, "pdfinfo", "Poppler pdfinfo parses output", "structural", "pass",
                       f"{pdfinfo.get('pages', '?')} pages, {pdfinfo.get('page size', '?')}")
        else:
            _check(checks, "pdfinfo", "Poppler pdfinfo parses output", "structural", "warn", "pdfinfo not installed")

        expected_pages = expected.get("page_count")
        if expected_pages is not None:
            status = "pass" if page_count == int(expected_pages) else "fail"
            _check(checks, "page_count", "Page count matches expectation", "structural", status,
                   f"expected {expected_pages}, found {page_count}")

        # --- Layout: Page dimensions & orientation ---
        expected_sizes = expected.get("page_sizes") or {}
        if expected_sizes:
            mismatches = []
            mismatch_pages = []
            for key, dims in expected_sizes.items():
                number = int(key)
                if 1 <= number <= page_count and len(dims) == 2:
                    page = doc[number - 1]
                    ew, eh = float(dims[0]), float(dims[1])
                    if abs(page.rect.width - ew) >= 2.0 or abs(page.rect.height - eh) >= 2.0:
                        mismatches.append(f"p{number}: {page.rect.width:.1f}x{page.rect.height:.1f} vs {ew:.1f}x{eh:.1f}")
                        mismatch_pages.append(number)
            _check(checks, "page_sizes", "Page dimensions & orientation preserved", "layout",
                   "pass" if not mismatches else "fail",
                   f"All {len(expected_sizes)} checked page(s) match" if not mismatches else "; ".join(mismatches[:5]),
                   affected_pages=mismatch_pages)
        elif expected.get("page_size") and page_count > 0:
            width, height = float(expected["page_size"][0]), float(expected["page_size"][1])
            mismatches = [
                p for p in range(1, page_count + 1)
                if abs(doc[p - 1].rect.width - width) >= 2.0 or abs(doc[p - 1].rect.height - height) >= 2.0
            ]
            _check(checks, "page_size", "Page dimensions preserved", "layout",
                   "pass" if not mismatches else "fail",
                   f"{width:.1f}x{height:.1f} pt" if not mismatches else f"Differs on pages {mismatches[:5]}",
                   affected_pages=mismatches)

        # --- Semantic: Absent text, present text, rotations, unchanged hashes ---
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
                _check(checks, f"absent:{text[:24]}", f'Text permanently removed: “{text}”', "semantic",
                       "fail", f"Still detectable on pages {offenders}", affected_pages=offenders)
            elif unverified:
                _check(checks, f"absent:{text[:24]}", f'Text permanently removed: “{text}”', "semantic",
                       "warn", "Could not confirm removal — " + "; ".join(unverified[:4]),
                       affected_pages=[p for p in pages if 1 <= p <= page_count])
            else:
                _check(checks, f"absent:{text[:24]}", f'Text permanently removed: “{text}”', "semantic",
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
            _check(checks, f"present:{text[:24]}", f'Text present: “{text[:40]}”', "semantic",
                   "pass" if not missing else "fail",
                   "Found on all target pages" if not missing else f"Not found on pages {missing}",
                   affected_pages=missing)

        expected_rotations = expected.get("rotations") or {}
        for page_number, angle in expected_rotations.items():
            number = int(page_number)
            if 1 <= number <= page_count:
                actual = doc[number - 1].rotation
                _check(checks, f"rotation:{number}", f"Page {number} rotation", "semantic",
                       "pass" if actual == (int(angle) % 360) else "fail",
                       f"expected {int(angle) % 360}°, found {actual}°",
                       affected_pages=[] if actual == (int(angle) % 360) else [number])

        unchanged_hashes = expected.get("unchanged_text_hashes") or {}
        if unchanged_hashes:
            altered = []
            for page_key, digest in unchanged_hashes.items():
                number = int(page_key)
                if 1 <= number <= page_count:
                    actual_digest = hashlib.sha256(doc[number - 1].get_text("text").encode("utf-8")).hexdigest()
                    if actual_digest != digest:
                        altered.append(number)
            _check(checks, "unchanged_text", "Unaffected pages retain text", "semantic",
                   "pass" if not altered else "fail",
                   f"{len(unchanged_hashes)} unaffected page(s) match" if not altered else f"Text changed on pages {altered}",
                   affected_pages=altered)

        # --- Typography: missing glyphs, font weight & size consistency ---
        placements = expected.get("layout_placements") or []
        glyph_failures: list[str] = []
        glyph_pages: list[int] = []
        for p_idx in range(1, page_count + 1):
            txt = doc[p_idx - 1].get_text("text")
            if "\ufffd" in txt:
                glyph_failures.append(f"p{p_idx}: replacement character U+FFFD found")
                glyph_pages.append(p_idx)
        for pl in placements:
            missing_g = pl.get("missing_glyphs") or []
            if missing_g:
                pno = int(pl.get("page", 1))
                glyph_failures.append(f"p{pno} ({pl.get('op_id', 'op')}): missing glyph(s) {missing_g}")
                glyph_pages.append(pno)
        _check(checks, "missing_glyphs", "Font glyph coverage", "typography",
               "pass" if not glyph_failures else "fail",
               "All characters supported by embedded/selected fonts" if not glyph_failures else "; ".join(glyph_failures[:5]),
               affected_pages=glyph_pages)

        col_groups: dict[str, list[dict]] = {}
        for pl in placements:
            ck = pl.get("column_key")
            if ck and pl.get("op_type") == "replace_text":
                col_groups.setdefault(str(ck), []).append(pl)
        consistency_issues: list[str] = []
        consistency_pages: list[int] = []
        for ck, items in col_groups.items():
            if len(items) < 2:
                continue
            sizes = [float(i.get("font_size") or 0.0) for i in items]
            weights = {str(i.get("font_weight") or "regular") for i in items}
            if sizes and (max(sizes) - min(sizes)) > 1.5:
                pno = int(items[0].get("page", 1))
                consistency_issues.append(f"{ck}: inconsistent font sizes {min(sizes):.1f}–{max(sizes):.1f} pt")
                consistency_pages.append(pno)
            if len(weights) > 1:
                pno = int(items[0].get("page", 1))
                consistency_issues.append(f"{ck}: inconsistent font weights {sorted(weights)}")
                consistency_pages.append(pno)
        if col_groups or placements:
            _check(checks, "font_consistency", "Column font size & weight consistency", "typography",
                   "pass" if not consistency_issues else "fail",
                   "Consistent typography across edited columns" if not consistency_issues else "; ".join(consistency_issues[:5]),
                   affected_pages=consistency_pages)

        # --- Layout: overflow, clipping, page bounds, overlaps, table borders, unexpected changes ---
        overflow_msgs: list[str] = []
        overflow_pages: list[int] = []
        for pl in placements:
            if not pl.get("fits", True) or float(pl.get("remaining", 0.0)) < 0.0:
                pno = int(pl.get("page", 1))
                reason = pl.get("reason") or f"overflowed container {pl.get('container_bounds')}"
                overflow_msgs.append(f"p{pno} [{pl.get('op_id', 'op')}]: {reason}")
                overflow_pages.append(pno)
        if placements:
            _check(checks, "text_overflow", "Text fits permitted containers without clipping", "layout",
                   "pass" if not overflow_msgs else "fail",
                   f"All {len(placements)} text placement(s) fit cleanly" if not overflow_msgs else "; ".join(overflow_msgs[:4]),
                   affected_pages=overflow_pages)

        out_of_bounds: list[str] = []
        oob_pages: list[int] = []
        for pno in range(1, page_count + 1):
            page = doc[pno - 1]
            cbox = page.cropbox
            try:
                pdict = page.get_text("dict", clip=pymupdf.INFINITE_RECT(), flags=0)
            except Exception:
                continue
            for block in pdict.get("blocks", []):
                if block.get("type") != 0:
                    continue
                for line in block.get("lines", []):
                    direction = line.get("dir", (1.0, 0.0))
                    if abs(direction[0] - 1.0) > 0.15 or abs(direction[1]) > 0.15:
                        continue
                    for span in line.get("spans", []):
                        if not (span.get("text") or "").strip():
                            continue
                        if float(span.get("size") or 0.0) > 36.0:
                            continue
                        sr = pymupdf.Rect(span.get("bbox", [0, 0, 0, 0]))
                        if sr.x0 < cbox.x0 - 3.0 or sr.y0 < cbox.y0 - 3.0 or sr.x1 > cbox.x1 + 3.0 or sr.y1 > cbox.y1 + 3.0:
                            out_of_bounds.append(f"p{pno}: '{span.get('text', '')[:16]}' outside page bounds")
                            oob_pages.append(pno)
                            break
        _check(checks, "page_bounds", "Text stays within page CropBox", "layout",
               "pass" if not out_of_bounds else "fail",
               "All text within page margins" if not out_of_bounds else "; ".join(out_of_bounds[:4]),
               affected_pages=oob_pages)

        pages_to_scan = sorted(set(expected.get("touched_pages") or list(range(1, page_count + 1))))
        pages_to_scan = [p for p in pages_to_scan if 1 <= p <= page_count]
        overlaps = _check_overlapping_spans(doc, pages_to_scan)
        _check(checks, "overlapping_text", "No overlapping text spans", "layout",
               "pass" if not overlaps else "fail",
               "No colliding text spans detected" if not overlaps else "; ".join(overlaps[:4]),
               affected_pages=[int(o.split(":")[0][1:]) for o in overlaps if o.startswith("p")] if overlaps else [])

        # Table border crossings / damaged borders (native + scanned).
        pre_rules = expected.get("pre_edit_rules") or {}
        border_issues, border_pages = _check_scanned_border_damage(doc, pre_rules, placements)
        # Also check native vector tables against placements.
        for pl in placements:
            pno = int(pl.get("page", 0))
            if pno < 1 or pno > page_count:
                continue
            v_rules, _, _ = detect_vector_rules(doc[pno - 1])
            cb = pl.get("container_bounds") or []
            db = pl.get("draw_box") or []
            if len(cb) == 4 and len(db) == 4 and pl.get("container_kind") == "table_cell":
                for vx in v_rules:
                    if not (cb[0] <= vx <= cb[2]) and (db[0] < vx - 2.0 < db[2] or db[0] < vx + 2.0 < db[2]):
                        border_issues.append(f"p{pno}: text crossed vector column rule x={vx:.1f}")
                        border_pages.append(pno)
        if pre_rules or placements:
            _check(checks, "table_boundaries", "Table boundaries and borders intact", "layout",
                   "pass" if not border_issues else "fail",
                   "No table border violations detected" if not border_issues else "; ".join(border_issues[:4]),
                   affected_pages=border_pages)

        if expected.get("localized_edits_only") and expected.get("source_path") and expected.get("approved_edit_regions"):
            diff_issues, diff_pages = _check_unexpected_pixel_changes(
                str(expected["source_path"]),
                doc,
                expected["approved_edit_regions"],
                pages_to_scan,
            )
            _check(checks, "approved_regions", "Visual changes confined to approved regions", "layout",
                   "pass" if not diff_issues else "fail",
                   "All pixel changes fall inside approved target regions" if not diff_issues else "; ".join(diff_issues[:4]),
                   affected_pages=diff_pages)

        # --- Financial reconciliation ---
        reconciliations = expected.get("reconciliations") or []
        for idx, rec in enumerate(reconciliations, start=1):
            issues = list(rec.get("reconciliation_issues") or [])
            ok = bool(rec.get("reconciles")) and not issues
            currency = str(rec.get("currency") or "INR")
            rounding_mode = str(rec.get("rounding_mode") or "half_up")
            try:
                sub_d = money(rec.get("subtotal", "0"), mode=rounding_mode)
                tax_d = money(rec.get("tax_total", "0"), mode=rounding_mode)
                rnd_d = money(rec.get("round_off", "0"), mode=rounding_mode)
                grand_d = money(rec.get("grand_total", "0"), mode=rounding_mode)
                if money(sub_d + tax_d + rnd_d, mode=rounding_mode) != grand_d:
                    ok = False
                    issues.append("subtotal + tax_total + round_off != grand_total")
                expected_words = amount_in_words(grand_d, currency=currency, mode=rounding_mode)
                if rec.get("amount_in_words") and rec.get("amount_in_words") != expected_words:
                    ok = False
                    issues.append("amount_in_words does not match grand_total")
                if rec.get("penny_drift_detected"):
                    ok = False
                    issues.append(f"Tax split penny drift detected ({rec.get('penny_drift_amount')})")
            except Exception as exc:
                ok = False
                issues.append(f"Invalid financial payload: {exc}")

            detail = f"Grand total {rec.get('grand_total_formatted', rec.get('grand_total'))} {currency}".strip()
            if issues:
                detail += " — " + "; ".join(issues[:3])
            _check(checks, f"calc:{idx}", f"Financial reconciliation #{idx}", "financial",
                   "pass" if ok else "fail", detail)

        # --- Structural: rendering (PyMuPDF + Poppler) & font table ---
        render_errors = []
        font_errors = []
        for number in range(1, page_count + 1):
            page = doc[number - 1]
            try:
                pix = page.get_pixmap(dpi=72)
                if pix.width == 0 or pix.height == 0:
                    render_errors.append(number)
            except Exception:
                render_errors.append(number)
            try:
                page.get_fonts()
            except Exception:
                font_errors.append(number)
        _check(checks, "render", "All pages render without errors", "structural",
               "pass" if not render_errors else "fail",
               "All pages rendered" if not render_errors else f"Failed pages: {render_errors}",
               affected_pages=render_errors)

        poppler_ok, poppler_detail, poppler_bad = _verify_poppler_render(path_str, pages_to_scan or [1])
        _check(checks, "poppler_render", "Poppler independent rendering check", "structural",
               "pass" if poppler_ok else "fail", poppler_detail, affected_pages=poppler_bad)

        if font_errors:
            _check(checks, "fonts", "Page font tables readable", "typography", "fail",
                   f"Font lookup errors on pages: {font_errors}", affected_pages=font_errors)

        expected_order = expected.get("page_order")
        if expected_order:
            _check(checks, "page_order", "Page order recorded", "structural", "pass", str(expected_order))

        # --- Document integrity ---
        src_path = expected.get("source_path")
        expected_src_sha = expected.get("original_sha256")
        if src_path and expected_src_sha and os.path.isfile(str(src_path)):
            actual_src_sha = sha256_file(str(src_path))
            _check(checks, "source_preserved", "Original source PDF preserved unchanged", "integrity",
                   "pass" if actual_src_sha == expected_src_sha else "fail",
                   "Source SHA-256 unchanged" if actual_src_sha == expected_src_sha else "Source PDF was modified!")

        if expected.get("mutated") and (expected.get("source_signed") or expected.get("source_has_signature_fields")):
            out_sigflags = 0
            try:
                out_sigflags = int(doc.get_sigflags() or 0)
            except Exception:
                out_sigflags = 0
            _check(
                checks,
                "signature_invalidation",
                "Cryptographic signature handling",
                "integrity",
                "warn",
                "Source PDF had digital signature(s); modified copy invalidates original cryptographic signatures and requires fresh authorisation."
                + (" (Original signature flags cleared/superseded.)" if out_sigflags <= 0 else ""),
            )

        protected_touches = expected.get("protected_touches") or []
        if protected_touches:
            touch_pages = sorted({int(t.get("page", 0)) for t in protected_touches if t.get("page")})
            reasons = [str(t.get("reason") or t.get("kind") or "protected region") for t in protected_touches[:3]]
            _check(
                checks,
                "protected_regions",
                "Protected authorization regions",
                "integrity",
                "warn",
                "Operation touched protected authorization/stamp region(s): " + "; ".join(reasons)
                + ". Consider generating an unsigned revision draft for fresh authorisation.",
                affected_pages=touch_pages,
            )
    finally:
        doc.close()

    digest = sha256_file(path_str)
    return _finish(_overall(checks), path_str, page_count, digest, size, checks, pdfinfo, expected, started)


def _category_summaries(checks: list[dict]) -> dict[str, dict]:
    summaries: dict[str, dict] = {}
    for cat in VALIDATION_CATEGORIES:
        cat_checks = [c for c in checks if c.get("category") == cat]
        failed = sum(1 for c in cat_checks if c["status"] == "fail")
        warned = sum(1 for c in cat_checks if c["status"] == "warn")
        passed = sum(1 for c in cat_checks if c["status"] == "pass")
        pages = sorted({p for c in cat_checks for p in (c.get("affected_pages") or [])})
        if failed > 0:
            status = "failed"
        elif warned > 0:
            status = "warning"
        else:
            status = "passed"
        summaries[cat] = {
            "status": status,
            "passed_count": passed,
            "warning_count": warned,
            "failed_count": failed,
            "critical_count": failed,
            "affected_pages": pages,
        }
    return summaries


def _finish(status: str, path: str, page_count: int | None, digest: str | None,
            size: int, checks: list[dict], pdfinfo: dict, expected: dict, started: float) -> dict:
    failed_count = sum(1 for c in checks if c["status"] == "fail")
    result = {
        "status": status,
        "export_blocked": failed_count > 0,
        "path": path,
        "page_count": page_count,
        "sha256": digest,
        "file_size": size,
        "passed_count": sum(1 for c in checks if c["status"] == "pass"),
        "warning_count": sum(1 for c in checks if c["status"] == "warn"),
        "failed_count": failed_count,
        "duration_ms": round((time.perf_counter() - started) * 1000.0, 1),
        "checks": checks,
        "categories": _category_summaries(checks),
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
