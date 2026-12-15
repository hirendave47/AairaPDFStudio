"""OCR helpers used for scanned pages (deterministic, Tesseract based).

Apple Vision is the primary OCR engine inside the app; this module is the
secondary/verification engine and the only OCR available to the Python engine.
Optional image preprocessing always runs on a temporary raster copy so the
original PDF is never altered or degraded.
"""

from __future__ import annotations

import os
import re
import tempfile

import pymupdf

from common import (EngineError, MAX_IMAGE_PIXELS_DEFAULT, find_tool,
                    normalize_whitespace, run_tool)


def tesseract_path() -> str:
    tool = find_tool("tesseract")
    if not tool:
        raise EngineError(
            "Tesseract is not installed. Install it with: brew install tesseract",
            "missing_tool",
            {"tool": "tesseract"},
        )
    return tool


def ocr_available() -> bool:
    return find_tool("tesseract") is not None


def render_page_png(page: pymupdf.Page, dpi: int = 300, clip: pymupdf.Rect | None = None,
                    max_pixels: int = MAX_IMAGE_PIXELS_DEFAULT) -> tuple[str, int]:
    """Render a page region to a temporary PNG and return ``(path, effective_dpi)``."""
    target = clip or page.rect
    scale = max(1.0, float(dpi) / 72.0)
    est_pixels = abs(target.width * target.height) * scale * scale
    effective_dpi = max(72, int(round(float(dpi))))
    if max_pixels > 0 and est_pixels > max_pixels:
        shrink = (max_pixels / est_pixels) ** 0.5
        effective_dpi = max(72, int(effective_dpi * shrink))

    pix = page.get_pixmap(dpi=effective_dpi, clip=clip)
    handle, path = tempfile.mkstemp(prefix="aaira-ocr-", suffix=".png")
    os.close(handle)
    pix.save(path)
    # Leptonica (used by Tesseract) fails on unresolved symlinked paths such as
    # /tmp/...; always hand it the canonical /private/... location.
    return os.path.realpath(path), effective_dpi


def preprocess_image(png_path: str, options: dict | None = None) -> str:
    """Apply optional non-destructive scan cleanup on a temporary PNG copy.

    Supported boolean/numeric keys in ``options``:
    ``grayscale``, ``contrast``, ``denoise``, ``rotate`` (degrees), ``deskew``.
    Returns the canonical path to the newly written temporary PNG (caller owns
    cleanup), or ``png_path`` unchanged if no option was enabled.
    """
    if not options:
        return png_path
    wants = any(options.get(k) for k in ("grayscale", "contrast", "denoise", "rotate", "deskew"))
    if not wants:
        return png_path

    from PIL import Image, ImageFilter, ImageOps

    image = Image.open(png_path)
    if options.get("grayscale"):
        image = ImageOps.grayscale(image)
    if options.get("contrast"):
        image = ImageOps.autocontrast(image, cutoff=1)
    if options.get("denoise"):
        image = image.filter(ImageFilter.MedianFilter(size=3))
    rotate_deg = float(options.get("rotate") or 0)
    if rotate_deg:
        image = image.rotate(-rotate_deg, expand=True, fillcolor=255 if image.mode == "L" else (255, 255, 255))

    if options.get("deskew"):
        try:
            import cv2
            import numpy as np

            arr = np.array(image.convert("L"))
            _, thresh = cv2.threshold(arr, 0, 255, cv2.THRESH_BINARY_INV + cv2.THRESH_OTSU)
            coords = np.column_stack(np.where(thresh > 0))
            if len(coords) > 50:
                angle = cv2.minAreaRect(coords)[-1]
                if angle < -45:
                    angle = -(90 + angle)
                else:
                    angle = -angle
                if 0.2 <= abs(angle) <= 15.0:
                    (h, w) = arr.shape[:2]
                    matrix = cv2.getRotationMatrix2D((w // 2, h // 2), angle, 1.0)
                    raw = np.array(image)
                    border = 255 if raw.ndim == 2 else (255, 255, 255)
                    rotated = cv2.warpAffine(raw, matrix, (w, h),
                                             flags=cv2.INTER_CUBIC,
                                             borderMode=cv2.BORDER_CONSTANT,
                                             borderValue=border)
                    image = Image.fromarray(rotated)
        except ImportError:
            pass

    handle, out_path = tempfile.mkstemp(prefix="aaira-ocr-prep-", suffix=".png")
    os.close(handle)
    image.save(out_path)
    return os.path.realpath(out_path)


def _tsv_words(png_path: str, psm: int = 6, language: str = "eng") -> list[dict]:
    tool = tesseract_path()
    proc = run_tool([tool, png_path, "stdout", "--psm", str(psm), "-l", language, "tsv"],
                    timeout=180,
                    env={"TMPDIR": os.path.dirname(png_path)})
    if proc["exit_code"] != 0:
        message = (proc["stderr"] or proc["stdout"]).strip()
        raise EngineError(f"Tesseract failed to read {os.path.basename(png_path)}: "
                          f"{message[:400] or 'no diagnostics'}",
                          "ocr_failed", {"exit_code": proc["exit_code"]})
    words = []
    for row in proc["stdout"].splitlines()[1:]:
        cols = row.split("\t")
        if len(cols) < 12:
            continue
        text = cols[11].strip()
        if not text:
            continue
        try:
            words.append({
                "block": int(cols[2]),
                "par": int(cols[3]),
                "line": int(cols[4]),
                "left": int(cols[6]),
                "top": int(cols[7]),
                "width": int(cols[8]),
                "height": int(cols[9]),
                "confidence": float(cols[10]) if cols[10] not in ("", "-1") else -1.0,
                "text": text,
            })
        except ValueError:
            continue
    return words


def _group_lines(words: list[dict]) -> list[dict]:
    grouped: dict[tuple, list[dict]] = {}
    for word in words:
        key = (word["block"], word["par"], word["line"])
        grouped.setdefault(key, []).append(word)
    lines = []
    for key, items in grouped.items():
        items.sort(key=lambda w: w["left"])
        left = min(w["left"] for w in items)
        top = min(w["top"] for w in items)
        right = max(w["left"] + w["width"] for w in items)
        bottom = max(w["top"] + w["height"] for w in items)
        lines.append({
            "key": key,
            "text": " ".join(w["text"] for w in items),
            "left": left,
            "top": top,
            "right": right,
            "bottom": bottom,
            "words": items,
        })
    lines.sort(key=lambda line: (line["top"], line["left"]))
    return lines


def _matches(text: str, target: str, mode: str) -> bool:
    haystack = normalize_whitespace(text).lower()
    needle = normalize_whitespace(target).lower()
    if not needle:
        return False
    if mode == "regex":
        try:
            return re.search(needle, haystack, re.IGNORECASE) is not None
        except re.error:
            return False
    if mode == "contains":
        return needle in haystack
    return haystack == needle


def load_ocr_sidecar(path: str) -> dict[int, list[dict]]:
    """Load precomputed per-page OCR lines/words exported by the macOS app.

    Expected JSON shape::
        {"pages": {"1": {"lines": [{"text": str, "rect": [x0, y0, x1, y1], "words": [...]}]}}}
    All rectangles use upright top-left PDF points matching PyMuPDF ``page.rect``.
    """
    import json
    import math

    def _valid_rect(raw) -> list[float] | None:
        if not isinstance(raw, (list, tuple)) or len(raw) != 4:
            return None
        try:
            vals = [float(v) for v in raw]
        except (TypeError, ValueError):
            return None
        if any(not math.isfinite(v) for v in vals) or vals[2] <= vals[0] or vals[3] <= vals[1]:
            return None
        return vals

    with open(path, "r", encoding="utf-8") as handle:
        payload = json.load(handle)
    raw_pages = payload.get("pages") if isinstance(payload, dict) else None
    if not isinstance(raw_pages, dict):
        return {}

    pages: dict[int, list[dict]] = {}
    for page_key, page_data in raw_pages.items():
        try:
            page_num = int(page_key)
        except (TypeError, ValueError):
            continue
        if not isinstance(page_data, dict):
            continue
        parsed_lines: list[dict] = []
        for raw_line in page_data.get("lines") or []:
            if not isinstance(raw_line, dict):
                continue
            text = str(raw_line.get("text") or "").strip()
            rect = _valid_rect(raw_line.get("rect"))
            if not text or rect is None:
                continue
            words: list[dict] = []
            for raw_word in raw_line.get("words") or []:
                if not isinstance(raw_word, dict):
                    continue
                wtext = str(raw_word.get("text") or "").strip()
                wrect = _valid_rect(raw_word.get("rect"))
                if not wtext or wrect is None:
                    continue
                words.append({
                    "text": wtext,
                    "rect": wrect,
                    "confidence": float(raw_word.get("confidence") or 0.0),
                })
            parsed_lines.append({
                "text": text,
                "rect": rect,
                "confidence": float(raw_line.get("confidence") or 0.0),
                "words": words,
            })
        parsed_lines.sort(key=lambda item: (item["rect"][1], item["rect"][0]))
        if parsed_lines:
            pages[page_num] = parsed_lines
    return pages


def _exact_word_span_rects(line: dict, target: str) -> list[pymupdf.Rect]:
    """Match a sequence of consecutive words inside an OCR line.

    Also tolerates formatted numeric/currency tokens split across adjacent OCR
    word boxes (e.g. ``1,19,915.25`` segmented at punctuation).
    """
    needle_tokens = normalize_whitespace(target).lower().split()
    words = line.get("words") or []
    if not needle_tokens or not words:
        return []
    word_tokens = [normalize_whitespace(w["text"]).lower() for w in words]
    rects: list[pymupdf.Rect] = []
    span = len(needle_tokens)
    if len(words) >= span:
        for start in range(0, len(word_tokens) - span + 1):
            if word_tokens[start:start + span] == needle_tokens:
                group = words[start:start + span]
                x0 = min(w["rect"][0] for w in group)
                y0 = min(w["rect"][1] for w in group)
                x1 = max(w["rect"][2] for w in group)
                y1 = max(w["rect"][3] for w in group)
                rects.append(pymupdf.Rect(x0, y0, x1, y1))
    if rects:
        return rects

    compact_needle = "".join(needle_tokens)
    if not compact_needle:
        return []
    for start in range(len(words)):
        combined = ""
        group = []
        for end in range(start, min(len(words), start + 12)):
            combined += word_tokens[end]
            group.append(words[end])
            if combined == compact_needle:
                x0 = min(w["rect"][0] for w in group)
                y0 = min(w["rect"][1] for w in group)
                x1 = max(w["rect"][2] for w in group)
                y1 = max(w["rect"][3] for w in group)
                rects.append(pymupdf.Rect(x0, y0, x1, y1))
                break
            if len(combined) >= len(compact_needle):
                break
    return rects


def _proportional_substring_rects(line: dict, target: str, require_boundaries: bool) -> list[pymupdf.Rect]:
    text = line.get("text") or ""
    if not text or not target:
        return []
    x0, y0, x1, y1 = line["rect"]
    width = x1 - x0
    total = len(text)
    if width <= 0 or total <= 0:
        return []
    pattern = re.escape(target)
    rects: list[pymupdf.Rect] = []
    for match in re.finditer(pattern, text, re.IGNORECASE):
        start, end = match.span()
        if require_boundaries:
            if start > 0 and text[start - 1].isalnum():
                continue
            if end < total and text[end].isalnum():
                continue
        rx0 = x0 + width * (start / total)
        rx1 = x0 + width * (end / total)
        if rx1 - rx0 >= 1.0:
            rects.append(pymupdf.Rect(rx0, y0, rx1, y1))
    return rects


def _match_ocr_lines(lines: list[dict], target_text: str, mode: str,
                     padding: float, prefer_span: bool = False) -> tuple[list[dict], list[pymupdf.Rect]]:
    matched: list[dict] = []
    expanded: list[pymupdf.Rect] = []
    for line in lines:
        if mode == "exact":
            if _matches(line["text"], target_text, "exact"):
                matched.append(line)
                r = pymupdf.Rect(line["rect"])
                expanded.append(pymupdf.Rect(r.x0 - padding, r.y0 - padding,
                                             r.x1 + padding, r.y1 + padding))
            else:
                span_rects = _exact_word_span_rects(line, target_text)
                if not span_rects:
                    span_rects = _proportional_substring_rects(line, target_text, require_boundaries=True)
                if span_rects:
                    matched.append(line)
                    for r in span_rects:
                        expanded.append(pymupdf.Rect(r.x0 - padding, r.y0 - padding,
                                                     r.x1 + padding, r.y1 + padding))
        elif _matches(line["text"], target_text, mode):
            matched.append(line)
            if prefer_span and mode == "contains":
                span_rects = _exact_word_span_rects(line, target_text)
                if not span_rects:
                    span_rects = _proportional_substring_rects(line, target_text, require_boundaries=False)
                if span_rects:
                    for r in span_rects:
                        expanded.append(pymupdf.Rect(r.x0 - padding, r.y0 - padding,
                                                     r.x1 + padding, r.y1 + padding))
                    continue
            r = pymupdf.Rect(line["rect"])
            expanded.append(pymupdf.Rect(r.x0 - padding, r.y0 - padding,
                                         r.x1 + padding, r.y1 + padding))
    return matched, expanded


def ocr_page_lines(page: pymupdf.Page, dpi: int = 300, psm: int = 6,
                   language: str = "eng", clip: pymupdf.Rect | None = None,
                   preprocess: dict | None = None) -> list[dict]:
    """OCR a page (or region) and return lines with rectangles in PDF points."""
    png, effective_dpi = render_page_png(page, dpi=dpi, clip=clip)
    scales = effective_dpi / 72.0
    processed = png
    try:
        processed = preprocess_image(png, preprocess)
        words = _tsv_words(processed, psm=psm, language=language)
    finally:
        for candidate in {png, processed}:
            try:
                os.unlink(candidate)
            except OSError:
                pass

    result = []
    origin_x = clip.x0 if clip else 0.0
    origin_y = clip.y0 if clip else 0.0
    for line in _group_lines(words):
        rect = pymupdf.Rect(
            origin_x + line["left"] / scales,
            origin_y + line["top"] / scales,
            origin_x + line["right"] / scales,
            origin_y + line["bottom"] / scales,
        )
        word_entries = [
            {
                "text": w["text"],
                "rect": [
                    round(origin_x + w["left"] / scales, 2),
                    round(origin_y + w["top"] / scales, 2),
                    round(origin_x + (w["left"] + w["width"]) / scales, 2),
                    round(origin_y + (w["top"] + w["height"]) / scales, 2),
                ],
                "confidence": round(max(0.0, w["confidence"]) / 100.0, 3),
            }
            for w in line["words"]
        ]
        confidences = [w["confidence"] for w in word_entries]
        avg_conf = round(sum(confidences) / len(confidences), 3) if confidences else 0.0
        result.append({
            "text": line["text"],
            "rect": [round(rect.x0, 2), round(rect.y0, 2), round(rect.x1, 2), round(rect.y1, 2)],
            "confidence": avg_conf,
            "words": word_entries,
        })
    return result


def locate_text(page: pymupdf.Page, target_text: str, mode: str = "exact",
                padding: float = 2.0, dpi: int = 300, language: str = "eng",
                clip: pymupdf.Rect | None = None, preprocess: dict | None = None,
                precomputed_lines: list[dict] | None = None,
                prefer_span: bool = False) -> dict:
    """Locate a text string on a page using native text, optional OCR sidecar, then Tesseract.

    Returns ``{"rects": [...], "source": "native"|"ocr_sidecar"|"ocr"|"none", "lines": [...]}``.
    """
    rects: list[pymupdf.Rect] = []
    native_lines: list[dict] = []

    if page.get_text("text").strip():
        hits = page.search_for(target_text) if mode != "regex" else []
        if hits:
            rects = [pymupdf.Rect(hit) for hit in hits]
        else:
            for block in page.get_text("dict").get("blocks", []):
                for line in block.get("lines", []):
                    text = "".join(span.get("text", "") for span in line.get("spans", []))
                    if _matches(text, target_text, mode):
                        rects.append(pymupdf.Rect(line["bbox"]))
                        native_lines.append({"text": text, "rect": list(line["bbox"])})
    if rects:
        expanded = [pymupdf.Rect(r.x0 - padding, r.y0 - padding, r.x1 + padding, r.y1 + padding)
                    for r in rects]
        return {
            "rects": [[round(v, 2) for v in r] for r in expanded],
            "source": "native",
            "lines": native_lines or [{"text": target_text, "rect": [round(v, 2) for v in r]}
                                      for r in rects],
        }

    if precomputed_lines:
        matched, expanded = _match_ocr_lines(
            precomputed_lines, target_text, mode=mode, padding=padding, prefer_span=prefer_span
        )
        if matched:
            return {
                "rects": [[round(v, 2) for v in r] for r in expanded],
                "source": "ocr_sidecar",
                "lines": matched,
                "ocr_available": True,
                "all_lines": [line["text"] for line in precomputed_lines][:400],
            }

    if not ocr_available():
        return {
            "rects": [],
            "source": "none",
            "lines": [],
            "ocr_available": bool(precomputed_lines),
        }

    lines = ocr_page_lines(page, dpi=dpi, language=language, clip=clip, preprocess=preprocess)
    matched, expanded = _match_ocr_lines(
        lines, target_text, mode=mode, padding=padding, prefer_span=prefer_span
    )
    return {
        "rects": [[round(v, 2) for v in r] for r in expanded],
        "source": "ocr" if matched else "none",
        "lines": matched,
        "ocr_available": True,
        "all_lines": [line["text"] for line in lines][:400],
    }


def _normalize_ocr_text(text: str, numeric_only: bool = False) -> str:
    """Normalize whitespace and punctuation/common OCR confusions for fallback matching inside a bbox."""
    cleaned = normalize_whitespace(text).lower().replace(",", "").replace(" ", "")
    if numeric_only:
        cleaned = (
            cleaned.replace(".", "")
            .replace("o", "0")
            .replace("i", "1")
            .replace("l", "1")
            .replace("s", "5")
            .replace("b", "8")
        )
    return cleaned


def locate_in_bbox_ocr(lines: list[dict], bbox: list[float], target_text: str,
                       padding: float = 1.5) -> list[list[float]]:
    """Fallback OCR matcher scoped strictly to an explicit ``bbox`` when exact text was OCR-garbled."""
    if not lines or len(bbox) != 4:
        return []
    clip = pymupdf.Rect([float(v) for v in bbox]) + (-4.0, -4.0, 4.0, 4.0)
    is_numeric = bool(re.search(r"\d", target_text))
    norm_target = _normalize_ocr_text(target_text, numeric_only=is_numeric)

    intersecting_words: list[dict] = []
    intersecting_lines: list[dict] = []
    for line in lines:
        lr = pymupdf.Rect(line["rect"])
        if not lr.intersects(clip):
            continue
        intersecting_lines.append(line)
        for word in line.get("words") or []:
            wr = pymupdf.Rect(word["rect"])
            if wr.intersects(clip):
                intersecting_words.append(word)

    # 1. Try normalized contiguous word-span matching inside the bbox.
    if norm_target and intersecting_words:
        for start in range(len(intersecting_words)):
            combined = ""
            group: list[dict] = []
            for end in range(start, min(len(intersecting_words), start + 8)):
                combined += _normalize_ocr_text(intersecting_words[end]["text"], numeric_only=is_numeric)
                group.append(intersecting_words[end])
                if combined == norm_target or (len(norm_target) >= 4 and norm_target in combined):
                    x0 = min(w["rect"][0] for w in group) - padding
                    y0 = min(w["rect"][1] for w in group) - padding
                    x1 = max(w["rect"][2] for w in group) + padding
                    y1 = max(w["rect"][3] for w in group) + padding
                    return [[round(x0, 2), round(y0, 2), round(x1, 2), round(y1, 2)]]
                if len(combined) > len(norm_target) + 4:
                    break

    # 2. Try normalized line-level match inside the bbox.
    if norm_target:
        for line in intersecting_lines:
            norm_line = _normalize_ocr_text(line["text"], numeric_only=is_numeric)
            if norm_line == norm_target or (len(norm_target) >= 4 and norm_target in norm_line):
                r = pymupdf.Rect(line["rect"])
                return [[round(r.x0 - padding, 2), round(r.y0 - padding, 2),
                         round(r.x1 + padding, 2), round(r.y1 + padding, 2)]]

    # 3. Digit-prefix / similarity match for OCR-garbled numeric cells (e.g. "1,182.2ął" vs "1,182.20")
    if is_numeric and intersecting_words:
        target_digits = re.sub(r"\D", "", norm_target)
        if len(target_digits) >= 3:
            for word in intersecting_words:
                word_digits = re.sub(r"\D", "", _normalize_ocr_text(word["text"], numeric_only=True))
                if len(word_digits) >= 3 and (word_digits[:3] == target_digits[:3] or word_digits in target_digits or target_digits in word_digits):
                    wr = word["rect"]
                    return [[round(wr[0] - padding, 2), round(wr[1] - padding, 2),
                             round(wr[2] + padding, 2), round(wr[3] + padding, 2)]]

    # 4. Only match a tight cell directly when target_text is explicitly wildcard "*".
    if target_text.strip() == "*" and 1 <= len(intersecting_words) <= 3:
        x0 = min(w["rect"][0] for w in intersecting_words) - padding
        y0 = min(w["rect"][1] for w in intersecting_words) - padding
        x1 = max(w["rect"][2] for w in intersecting_words) + padding
        y1 = max(w["rect"][3] for w in intersecting_words) + padding
        return [[round(x0, 2), round(y0, 2), round(x1, 2), round(y1, 2)]]

    return []


def ocr_page_text(page_number: int, pdf_path: str, dpi: int = 300, language: str = "eng",
                  preprocess: dict | None = None) -> dict:
    doc = pymupdf.open(pdf_path)
    try:
        if page_number < 1 or page_number > doc.page_count:
            raise EngineError(f"Page {page_number} out of range", "invalid_page")
        page = doc[page_number - 1]
        lines = ocr_page_lines(page, dpi=dpi, language=language, preprocess=preprocess)
    finally:
        doc.close()
    return {
        "page": page_number,
        "text": "\n".join(line["text"] for line in lines),
        "lines": lines,
    }
