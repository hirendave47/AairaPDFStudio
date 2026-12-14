"""OCR helpers used for scanned pages (deterministic, Tesseract based).

Apple Vision is the primary OCR engine inside the app; this module is the
secondary/verification engine and the only OCR available to the Python engine.
"""

from __future__ import annotations

import os
import re

import pymupdf

from common import EngineError, find_tool, normalize_whitespace, run_tool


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


def render_page_png(page: pymupdf.Page, dpi: int = 300, clip: pymupdf.Rect | None = None) -> str:
    """Render a page region to a temporary PNG and return its path."""
    import tempfile

    pix = page.get_pixmap(dpi=dpi, clip=clip)
    handle, path = tempfile.mkstemp(prefix="aaira-ocr-", suffix=".png")
    os.close(handle)
    pix.save(path)
    # Leptonica (used by Tesseract) fails on unresolved symlinked paths such as
    # /tmp/...; always hand it the canonical /private/... location.
    return os.path.realpath(path)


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
    return haystack == needle or needle in haystack


def ocr_page_lines(page: pymupdf.Page, dpi: int = 300, psm: int = 6,
                   language: str = "eng", clip: pymupdf.Rect | None = None) -> list[dict]:
    """OCR a page (or region) and return lines with rectangles in PDF points."""
    scales = dpi / 72.0
    png = render_page_png(page, dpi=dpi, clip=clip)
    try:
        words = _tsv_words(png, psm=psm, language=language)
    finally:
        try:
            os.unlink(png)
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
        result.append({
            "text": line["text"],
            "rect": [round(rect.x0, 2), round(rect.y0, 2), round(rect.x1, 2), round(rect.y1, 2)],
            "words": [
                {
                    "text": w["text"],
                    "rect": [
                        round(origin_x + w["left"] / scales, 2),
                        round(origin_y + w["top"] / scales, 2),
                        round(origin_x + (w["left"] + w["width"]) / scales, 2),
                        round(origin_y + (w["top"] + w["height"]) / scales, 2),
                    ],
                    "confidence": round(w["confidence"] / 100.0, 3),
                }
                for w in line["words"]
            ],
        })
    return result


def locate_text(page: pymupdf.Page, target_text: str, mode: str = "exact",
                padding: float = 2.0, dpi: int = 300, language: str = "eng",
                clip: pymupdf.Rect | None = None) -> dict:
    """Locate a text string on a page using native text first, OCR as fallback.

    Returns {"rects": [...], "source": "native"|"ocr"|"none", "lines": [...]}.
    """
    rects: list[pymupdf.Rect] = []
    native_lines: list[dict] = []

    if page.get_text("text").strip():
        hits = page.search_for(target_text) if mode != "regex" else []
        if hits:
            rects = [pymupdf.Rect(hit) for hit in hits]
        elif mode == "regex" or not hits:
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

    if not ocr_available():
        return {"rects": [], "source": "none", "lines": [], "ocr_available": False}

    lines = ocr_page_lines(page, dpi=dpi, language=language, clip=clip)
    matched = [line for line in lines if _matches(line["text"], target_text, mode)]
    expanded = []
    for line in matched:
        r = pymupdf.Rect(line["rect"])
        expanded.append(pymupdf.Rect(r.x0 - padding, r.y0 - padding,
                                     r.x1 + padding, r.y1 + padding))
    return {
        "rects": [[round(v, 2) for v in r] for r in expanded],
        "source": "ocr" if matched else "none",
        "lines": matched,
        "ocr_available": True,
        "all_lines": [line["text"] for line in lines][:400],
    }


def ocr_page_text(page_number: int, pdf_path: str, dpi: int = 300, language: str = "eng") -> dict:
    doc = pymupdf.open(pdf_path)
    if page_number < 1 or page_number > doc.page_count:
        raise EngineError(f"Page {page_number} out of range", "invalid_page")
    page = doc[page_number - 1]
    lines = ocr_page_lines(page, dpi=dpi, language=language)
    doc.close()
    return {
        "page": page_number,
        "text": "\n".join(line["text"] for line in lines),
        "lines": lines,
    }
