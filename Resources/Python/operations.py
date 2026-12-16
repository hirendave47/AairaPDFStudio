"""Typed operation registry for deterministic PDF modification.

Every operation is implemented explicitly. Nothing here evaluates model output
as code; the caller passes a validated plan whose operations are looked up by
type in ``OPERATIONS``.
"""

from __future__ import annotations

import json
import os
import tempfile
from datetime import datetime, timezone
from pathlib import Path

import pymupdf

from common import EngineError, find_tool, parse_color, resolve_pages, run_tool, sanitize_path
from layout_engine import (
    analyze_page_layout,
    infer_column_typography,
    resolve_permitted_region,
)
from layout_models import LayoutContainer, LayoutPadding, PageLayout
from ocr_engine import locate_in_bbox_ocr, locate_text, ocr_available, ocr_page_lines
import typography

# ---------------------------------------------------------------------------
# Registry metadata (also mirrored by the Swift OperationCatalog)
# ---------------------------------------------------------------------------

OPERATIONS: dict[str, dict] = {}
VALID_BASE14_FONTS = {
    "helv", "hebo", "heit", "hebi",
    "tiro", "tibo", "tiit", "tibi",
    "cour", "cobo", "coit", "cobi",
}
FONT_ALIASES = {
    "helv-bold": "hebo",
    "helvetica-bold": "hebo",
    "helv-italic": "heit",
    "tiro-bold": "tibo",
    "times-bold": "tibo",
    "tiro-italic": "tiit",
    "cour-bold": "cobo",
    "courier-bold": "cobo",
}


def operation(name: str, requires_text: bool = False, mutates: bool = True):
    def decorator(func):
        OPERATIONS[name] = {
            "name": name,
            "requires_text": requires_text,
            "mutates": mutates,
            "handler": func,
        }
        return func
    return decorator


def _normalize_font(name: str | None) -> str:
    if not name:
        return "helv"
    lowered = name.strip().lower()
    mapped = FONT_ALIASES.get(lowered, lowered)
    return mapped if mapped in VALID_BASE14_FONTS else "helv"


def _rect_list(values) -> list[pymupdf.Rect]:
    rects = []
    for value in values or []:
        if isinstance(value, dict):
            value = [value.get("x0"), value.get("y0"), value.get("x1"), value.get("y1")]
        if not isinstance(value, (list, tuple)) or len(value) != 4:
            raise EngineError(f"Invalid rectangle: {value!r}", "invalid_rect")
        rect = pymupdf.Rect(*[float(v) for v in value])
        if rect.width <= 0 or rect.height <= 0:
            raise EngineError(f"Rectangle must have positive area: {value!r}", "invalid_rect")
        rects.append(rect)
    return rects


def _page_numbers(op: dict, page_count: int) -> list[int]:
    if "pages" in op and op["pages"] is not None:
        return resolve_pages(op["pages"], page_count)
    if "page" in op and op["page"] is not None:
        return resolve_pages(op["page"], page_count)
    return list(range(1, page_count + 1))


def _is_scanned(page: pymupdf.Page) -> bool:
    return not page.get_text("text").strip() and len(page.get_image_info()) > 0


def _job_output_path(op: dict, context: dict, default_name: str) -> str:
    """Resolve a side-output path strictly inside the private job directory."""
    job_dir = sanitize_path(context["job_dir"])
    requested = op.get("output")
    if requested:
        return str(sanitize_path(requested, allowed_roots=[job_dir]))
    return str(job_dir / default_name)


# ---------------------------------------------------------------------------
# Text & redaction operations
# ---------------------------------------------------------------------------

def redact_rects(page: pymupdf.Page, rects: list[pymupdf.Rect], fill=(1.0, 1.0, 1.0),
                 pixel_redaction: bool = True, preserve_text: bool = False) -> None:
    for rect in rects:
        page.add_redact_annot(rect, fill=fill)
    images = pymupdf.PDF_REDACT_IMAGE_PIXELS if pixel_redaction else pymupdf.PDF_REDACT_IMAGE_NONE
    text_mode = getattr(pymupdf, "PDF_REDACT_TEXT_NONE", 1) if preserve_text else getattr(pymupdf, "PDF_REDACT_TEXT_REMOVE", 0)
    page.apply_redactions(images=images, text=text_mode)


def _sample_region_style(
    page: pymupdf.Page, rect: pymupdf.Rect
) -> tuple[tuple[float, float, float], tuple[float, float, float], bool]:
    """Sample background fill, ink foreground RGB (0–1), and boldness around a scanned box."""
    default = ((1.0, 1.0, 1.0), (0.0, 0.0, 0.0), False)
    try:
        clip = pymupdf.Rect(
            max(page.rect.x0, rect.x0 - 3.0),
            max(page.rect.y0, rect.y0 - 3.0),
            min(page.rect.x1, rect.x1 + 3.0),
            min(page.rect.y1, rect.y1 + 3.0),
        )
        if clip.width < 2.0 or clip.height < 2.0:
            return default
        pix = page.get_pixmap(dpi=150, clip=clip, colorspace=pymupdf.csRGB, alpha=False)
        w, h = pix.width, pix.height
        if w < 4 or h < 4:
            return default
        data = pix.samples
        border: list[tuple[int, int, int]] = []
        inner: list[tuple[float, int, int, int]] = []
        stride = w * 3
        for y in range(h):
            row_off = y * stride
            is_border_y = y <= 1 or y >= h - 2
            for x in range(w):
                idx = row_off + x * 3
                r, g, b = data[idx], data[idx + 1], data[idx + 2]
                if is_border_y or x <= 1 or x >= w - 2:
                    border.append((r, g, b))
                else:
                    lum = 0.299 * r + 0.587 * g + 0.114 * b
                    inner.append((lum, r, g, b))
        if not border:
            return default
        # Exclude dark table gridlines/ink from border samples, then take the 80th percentile
        # so slight scanner shadows don't produce gray/brownish patches.
        paper_border = [p for p in border if (0.299 * p[0] + 0.587 * p[1] + 0.114 * p[2]) >= 170.0]
        if paper_border:
            border = paper_border
        p80 = min(len(border) - 1, int(len(border) * 0.80))
        bg_r = sorted(p[0] for p in border)[p80]
        bg_g = sorted(p[1] for p in border)[p80]
        bg_b = sorted(p[2] for p in border)[p80]
        bg_lum = 0.299 * bg_r + 0.587 * bg_g + 0.114 * bg_b
        if bg_lum >= 225.0 and (max(bg_r, bg_g, bg_b) - min(bg_r, bg_g, bg_b)) <= 20:
            bg = (1.0, 1.0, 1.0)
        else:
            bg = (bg_r / 255.0, bg_g / 255.0, bg_b / 255.0)

        fg = (0.08, 0.08, 0.08) if bg_lum >= 128.0 else (0.95, 0.95, 0.95)
        is_bold = False
        if inner:
            inner.sort(key=lambda item: item[0], reverse=(bg_lum < 128.0))
            sample_count = max(1, len(inner) // 8)
            ink = inner[:sample_count]
            imid = len(ink) // 2
            fg_r = sorted(p[1] for p in ink)[imid]
            fg_g = sorted(p[2] for p in ink)[imid]
            fg_b = sorted(p[3] for p in ink)[imid]
            fg_lum = 0.299 * fg_r + 0.587 * fg_g + 0.114 * fg_b
            if abs(bg_lum - fg_lum) >= 40.0:
                fg = (fg_r / 255.0, fg_g / 255.0, fg_b / 255.0)
            dark_count = sum(1 for item in inner if abs(item[0] - bg_lum) >= 50.0)
            ink_ratio = dark_count / max(1, len(inner))
            # Require heavier stroke coverage (and avoid tiny tight boxes falsely reading as bold).
            is_bold = ink_ratio >= 0.30 and (w >= 24 or len(inner) >= 240)
        return (bg, fg, is_bold)
    except Exception:
        return default


def _sample_region_colors(
    page: pymupdf.Page, rect: pymupdf.Rect
) -> tuple[tuple[float, float, float], tuple[float, float, float]]:
    """Sample background fill and ink foreground RGB (0–1) around a scanned box."""
    bg, fg, _ = _sample_region_style(page, rect)
    return (bg, fg)


def _get_page_layout(page: pymupdf.Page, page_number: int, context: dict) -> PageLayout:
    """Return cached pre-edit PageLayout for ``page_number`` so table borders stay known."""
    layouts = context.setdefault("pre_edit_layouts", {})
    if page_number not in layouts:
        ocr_sidecar = context.get("ocr_sidecar") or {}
        layouts[page_number] = analyze_page_layout(page, page_number, ocr_lines=ocr_sidecar.get(page_number))
    return layouts[page_number]


def _record_placement(context: dict, entry: dict) -> None:
    context.setdefault("layout_placements", []).append(entry)


def _record_protected_touch(context: dict, layout: PageLayout, rect: pymupdf.Rect, op_id: str, op_type: str) -> None:
    for region in layout.protected_regions:
        rb = pymupdf.Rect(region.bounds)
        if rect.intersects(rb):
            context.setdefault("protected_touches", []).append({
                "op_id": op_id,
                "op_type": op_type,
                "page": layout.page,
                "region_id": region.id,
                "kind": region.kind,
                "reason": region.reason,
            })


def _update_ocr_sidecar(sidecar_lines: list[dict] | None, rects: list[pymupdf.Rect],
                        replacement: str | None = None) -> None:
    """Keep in-memory OCR sidecar fresh across multiple operations on the same page."""
    if not sidecar_lines:
        return
    for rect in rects:
        for line in sidecar_lines:
            words = line.get("words")
            if words:
                kept = []
                for word in words:
                    wr = pymupdf.Rect(word["rect"])
                    cx = (wr.x0 + wr.x1) / 2.0
                    cy = (wr.y0 + wr.y1) / 2.0
                    if not rect.contains(pymupdf.Point(cx, cy)):
                        kept.append(word)
                if len(kept) != len(words):
                    line["words"] = kept
                    line["text"] = " ".join(w["text"] for w in kept)
            else:
                lr = pymupdf.Rect(line["rect"])
                cx = (lr.x0 + lr.x1) / 2.0
                cy = (lr.y0 + lr.y1) / 2.0
                if rect.contains(pymupdf.Point(cx, cy)):
                    line["text"] = ""
        if replacement:
            rbox = [round(rect.x0, 2), round(rect.y0, 2), round(rect.x1, 2), round(rect.y1, 2)]
            sidecar_lines.append({
                "text": replacement,
                "rect": rbox,
                "confidence": 1.0,
                "words": [{"text": replacement, "rect": rbox, "confidence": 1.0}],
            })


@operation("remove_text")
def remove_text(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    target = (op.get("target_text") or "").strip()
    if not target:
        raise EngineError("remove_text requires 'target_text'", "invalid_operation")
    mode = op.get("match", "exact")
    padding = float(op.get("padding", 2.0))
    fill = parse_color(op.get("fill"), (1.0, 1.0, 1.0))
    language = op.get("ocr_language") or context.get("ocr_language", "eng")
    ocr_sidecar = context.get("ocr_sidecar") or {}
    pages = _page_numbers(op, doc.page_count)
    results = []

    for number in pages:
        page = doc[number - 1]
        layout = _get_page_layout(page, number, context)
        found = locate_text(page, target, mode=mode, padding=padding, language=language,
                            preprocess=context.get("ocr_preprocess"),
                            precomputed_lines=ocr_sidecar.get(number))
        if not found["rects"]:
            results.append({
                "page": number, "removed": 0, "source": found["source"],
                "warning": "Target text not found on this page",
            })
            continue
        rects = _rect_list(found["rects"])
        for rect in rects:
            _record_protected_touch(context, layout, rect, op.get("id") or "remove_text", "remove_text")
            context.setdefault("approved_edit_regions", {}).setdefault(number, []).append(
                [round(v, 2) for v in rect]
            )
        pixel = (_is_scanned(page)
                 or found["source"] in ("ocr", "ocr_sidecar")
                 or bool(op.get("pixel_redaction", False)))
        redact_rects(page, rects, fill=fill, pixel_redaction=pixel)
        if pixel:
            context["rewrote_images"] = True
            _update_ocr_sidecar(ocr_sidecar.get(number), rects, replacement=None)
        context["mutated"] = True
        results.append({
            "page": number,
            "removed": len(rects),
            "rects": [[round(v, 2) for v in r] for r in rects],
            "source": found["source"],
            "pixel_redaction": pixel,
            "matched_lines": [line["text"] for line in found.get("lines", [])][:10],
        })

    total = sum(item["removed"] for item in results)
    return {
        "status": "ok" if total else "warning",
        "message": f"Removed {total} occurrence(s) of “{target}”",
        "pages": [r["page"] for r in results if r["removed"]],
        "details": {"target": target, "occurrences": total, "pages": results},
    }


@operation("redact_region")
def redact_region(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    """Permanently redact an explicit rectangle (text and underlying pixels)."""
    if op.get("bbox") is None:
        raise EngineError("redact_region requires 'bbox'", "invalid_operation")
    rects = _rect_list([op["bbox"]])
    raw_fill = op.get("fill")
    auto_fill = isinstance(raw_fill, str) and raw_fill.strip().lower() == "auto"
    fill = parse_color(raw_fill, (0.0, 0.0, 0.0)) if not auto_fill else (1.0, 1.0, 1.0)
    pixel = bool(op.get("pixel_redaction", True))
    pages = _page_numbers(op, doc.page_count)
    for number in pages:
        page = doc[number - 1]
        layout = _get_page_layout(page, number, context)
        _record_protected_touch(context, layout, rects[0], op.get("id") or "redact_region", "redact_region")
        context.setdefault("approved_edit_regions", {}).setdefault(number, []).append(
            [round(v, 2) for v in rects[0]]
        )
        page_fill = _sample_region_colors(page, rects[0])[0] if auto_fill else fill
        redact_rects(page, rects, fill=page_fill, pixel_redaction=pixel,
                     preserve_text=(pixel and bool(page.get_image_info())))
        if pixel and page.get_image_info():
            context["rewrote_images"] = True
    context["mutated"] = True
    return {
        "status": "ok",
        "message": f"Redacted region on {len(pages)} page(s)",
        "pages": pages,
        "details": {"bbox": [round(v, 2) for v in rects[0]], "pixel_redaction": pixel},
    }


@operation("replace_text", requires_text=False)
def replace_text(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    target = (op.get("target_text") or "").strip()
    replacement = op.get("replacement_text", "")
    if not target:
        raise EngineError("replace_text requires 'target_text'", "invalid_operation")
    pages = _page_numbers(op, doc.page_count)
    align = int(op.get("align", 0))
    ocr_language = context.get("ocr_language", "eng")
    ocr_sidecar = context.get("ocr_sidecar") or {}
    explicit_fill = parse_color(op.get("fill"), (1.0, 1.0, 1.0)) if op.get("fill") else None
    explicit_color = parse_color(op.get("text_color"), (0.0, 0.0, 0.0)) if op.get("text_color") else None
    explicit_size = float(op["font_size"]) if op.get("font_size") else None
    results = []

    for number in pages:
        page = doc[number - 1]
        has_native_text = bool(page.get_text("text").strip())
        scanned_page = _is_scanned(page)
        # Keep vertical padding tight on scanned tables so adjacent rows' fill rects don't clip neighbors.
        padding = float(op.get("padding", 0.4 if (has_native_text and not scanned_page) else 0.5))
        precomputed = ocr_sidecar.get(number)
        found = locate_text(
            page,
            target,
            mode=op.get("match", "exact"),
            padding=padding,
            language=ocr_language,
            preprocess=context.get("ocr_preprocess"),
            precomputed_lines=precomputed,
            prefer_span=True,
        )
        raw_rects = _rect_list(found["rects"])
        bbox_filter = op.get("bbox")
        if bbox_filter is not None and len(bbox_filter) == 4:
            exact_box = pymupdf.Rect([float(v) for v in bbox_filter])
            center_clip = exact_box + (-2.0, -1.0, 2.0, 1.0)
            clip = exact_box + (-4.0, -4.0, 4.0, 4.0)
            rects = [r for r in raw_rects if center_clip.contains(pymupdf.Point((r.x0 + r.x1) / 2.0, (r.y0 + r.y1) / 2.0))]
            if not rects:
                rects = [r for r in raw_rects if r.intersects(clip)]
            if not rects and not has_native_text:
                fallback_lines = precomputed
                if not fallback_lines and ocr_available():
                    fallback_lines = ocr_page_lines(
                        page, language=ocr_language, clip=clip, preprocess=context.get("ocr_preprocess")
                    )
                bbox_hits = locate_in_bbox_ocr(fallback_lines or [], bbox_filter, target, padding=padding)
                if bbox_hits:
                    rects = _rect_list(bbox_hits)
                    found["source"] = "ocr_sidecar" if precomputed else "ocr"
        else:
            rects = raw_rects
        if not rects:
            if raw_rects and bbox_filter is not None:
                warning = "Target text found on page, but not inside the specified bbox"
            elif not has_native_text and not found.get("ocr_available", False):
                warning = "Page has no text layer and no OCR data is available"
            else:
                warning = "Target text not found"
            results.append({"page": number, "replaced": 0, "source": found["source"], "warning": warning})
            continue

        layout = _get_page_layout(page, number, context)
        via_ocr = found["source"] in ("ocr", "ocr_sidecar") or not has_native_text
        sampled = [_sample_region_style(page, rect) if via_ocr else ((1.0, 1.0, 1.0), (0.0, 0.0, 0.0), False)
                   for rect in rects]

        # Capture native span attributes BEFORE redaction removes the original text spans.
        native_attrs = [{} if via_ocr else _find_span_attributes(page, target, near_rect=rect) for rect in rects]

        # Resolve permitted containers and column-consistent typography BEFORE erasing pixels.
        col_cache = context.setdefault("column_styles", {})
        resolved_items: list[tuple[pymupdf.Rect, LayoutContainer, dict, tuple[float, float, float], str, str, bool, float]] = []
        explicit_font = op.get("font")
        for rect, (bg, fg, is_bold), attrs in zip(rects, sampled, native_attrs):
            _record_protected_touch(context, layout, rect, op.get("id") or "replace_text", "replace_text")
            container = resolve_permitted_region(layout, rect, explicit_bbox=bbox_filter)
            # If this is a scanned page and no table cell container was found via rules, still
            # keep tight vertical safety around the target box while allowing explicit bbox bounds.
            if not container.single_line and bbox_filter is not None and len(bbox_filter) == 4:
                ex = [float(v) for v in bbox_filter]
                container = LayoutContainer(
                    id=container.id,
                    kind=container.kind,
                    page=number,
                    bounds=(
                        max(container.bounds[0], ex[0] - 1.5),
                        max(container.bounds[1], ex[1] - 1.5),
                        min(container.bounds[2], ex[2] + 1.5),
                        min(container.bounds[3], ex[3] + 2.0),
                    ),
                    padding=LayoutPadding(top=1.0, right=1.5, bottom=1.0, left=1.5),
                    style_name=container.style_name,
                    single_line=("\n" not in replacement and (ex[3] - ex[1]) <= 24.0),
                )

            if explicit_font:
                family, weight, italic = typography.normalize_family_and_weight(explicit_font)
            elif not via_ocr and attrs.get("raw_font"):
                family, weight, italic = typography.normalize_family_and_weight(attrs["raw_font"])
            else:
                family, weight, italic = "sans", ("bold" if is_bold else "regular"), False

            col_key = (number, round(container.bounds[0], 0), round(container.bounds[2], 0))
            if via_ocr and not explicit_font:
                if col_key in col_cache and explicit_size is None:
                    cached_size, cached_weight = col_cache[col_key]
                    target_size = cached_size
                    weight = cached_weight
                else:
                    col_size, col_weight = infer_column_typography(
                        page, layout, rect, ocr_lines=precomputed, sample_style_fn=_sample_region_style
                    )
                    unpadded_h = max(4.0, rect.height - 2.0 * padding)
                    target_size = explicit_size if explicit_size is not None else (
                        col_size if col_size is not None else round(min(36.0, max(6.0, unpadded_h * 0.84)), 1)
                    )
                    if col_weight is not None:
                        weight = col_weight
                    if explicit_size is None:
                        col_cache[col_key] = (target_size, weight)
            else:
                target_size = explicit_size if explicit_size is not None else float(attrs.get("size") or 10.0)

            color = explicit_color if explicit_color is not None else (
                fg if via_ocr else attrs.get("color", (0.0, 0.0, 0.0))
            )
            resolved_items.append((rect, container, attrs, color, family, weight, italic, target_size))

        for rect, (bg, _, _) in zip(rects, sampled):
            rect_fill = explicit_fill if explicit_fill is not None else bg
            page.add_redact_annot(rect, fill=rect_fill)
            context.setdefault("approved_edit_regions", {}).setdefault(number, []).append(
                [round(v, 2) for v in rect]
            )
        redact_mode = pymupdf.PDF_REDACT_IMAGE_PIXELS if via_ocr else pymupdf.PDF_REDACT_IMAGE_NONE
        text_mode = getattr(pymupdf, "PDF_REDACT_TEXT_NONE", 1) if via_ocr else getattr(pymupdf, "PDF_REDACT_TEXT_REMOVE", 0)
        page.apply_redactions(images=redact_mode, text=text_mode)
        if via_ocr:
            context["rewrote_images"] = True
            _update_ocr_sidecar(precomputed, rects, replacement=replacement)

        last_fontname = "helv"
        last_fontsize = explicit_size or 10.0
        overflows = 0
        layout_failures: list[str] = []
        op_id = op.get("id") or "replace_text"

        for rect, container, _, color, family, weight, italic, target_size in resolved_items:
            font = typography.resolve_font(family=family, weight=weight, italic=italic, text=replacement)
            font_key = typography.ensure_page_font(page, font)
            fit = typography.fit_text_in_container(
                replacement,
                container=container,
                font=font,
                target_font_size=target_size,
                align=align,
                allow_shrink=(explicit_size is None),
                min_font_size=5.5,
                single_line=container.single_line or ("\n" not in replacement and container.bounds[3] - container.bounds[1] <= 24.0),
            )
            context.setdefault("approved_edit_regions", {}).setdefault(number, []).append(
                [round(v, 2) for v in fit.box]
            )
            remaining = page.insert_textbox(
                fit.box,
                replacement,
                fontsize=fit.font_size,
                fontname=font_key,
                color=color,
                align=align,
            )
            placed_ok = bool(fit.fits and remaining >= 0 and not fit.missing_glyphs)
            failure_reason = fit.reason
            if remaining < 0 and not failure_reason:
                failure_reason = f"PyMuPDF insert_textbox overflowed (remaining={remaining:.2f})"
            if not placed_ok:
                overflows += 1
                if failure_reason:
                    layout_failures.append(failure_reason)

            _record_placement(context, {
                "op_id": op_id,
                "op_type": "replace_text",
                "page": number,
                "text": replacement,
                "container_id": container.id,
                "container_kind": container.kind,
                "container_bounds": [round(v, 2) for v in container.bounds],
                "draw_box": [round(v, 2) for v in fit.box],
                "column_key": f"p{number}:{int(round(container.bounds[0]))}-{int(round(container.bounds[2]))}",
                "font_family": font.family,
                "font_weight": font.weight,
                "font_size": round(fit.font_size, 2),
                "target_font_size": round(target_size, 2),
                "fits": placed_ok,
                "remaining": round(float(remaining), 2),
                "wrapped": fit.wrapped,
                "missing_glyphs": fit.missing_glyphs,
                "reason": failure_reason,
            })
            last_fontname = font.base14
            last_fontsize = fit.font_size

        context["mutated"] = True
        entry = {
            "page": number,
            "replaced": len(rects),
            "font": last_fontname,
            "font_size": last_fontsize,
            "source": found["source"],
            "pixel_redaction": via_ocr,
            "overflows": overflows,
        }
        if overflows:
            entry["warning"] = "; ".join(layout_failures[:2]) or f"{overflows} replacement box(es) overflowed/clipped"
        results.append(entry)

    total = sum(item.get("replaced", 0) for item in results)
    has_overflow = any("warning" in item and item.get("replaced", 0) > 0 for item in results)
    return {
        "status": "warning" if (total == 0 or has_overflow) else "ok",
        "message": f"Replaced {total} occurrence(s)",
        "pages": [r["page"] for r in results if r.get("replaced")],
        "details": {"target": target, "replacement": replacement, "pages": results},
    }


def _find_span_attributes(page: pymupdf.Page, target: str, near_rect: pymupdf.Rect | None = None) -> dict:
    attributes: dict = {}
    try:
        page_dict = page.get_text("dict")
    except Exception:
        return attributes
    needle = target.lower()
    fallback: dict = {}
    for block in page_dict.get("blocks", []):
        for line in block.get("lines", []):
            for span in line.get("spans", []):
                if needle in span.get("text", "").lower():
                    attrs = {
                        "size": span.get("size"),
                        "font": _map_font(span.get("font", "")),
                        "raw_font": span.get("font", ""),
                        "color": _int_to_rgb(span.get("color", 0)),
                    }
                    if near_rect is not None:
                        srect = pymupdf.Rect(span.get("bbox", [0, 0, 0, 0]))
                        if srect.intersects(near_rect + (-2.0, -2.0, 2.0, 2.0)):
                            return attrs
                        if not fallback:
                            fallback = attrs
                    else:
                        return attrs
    return fallback or attributes


def _map_font(name: str) -> str:
    lowered = (name or "").lower()
    is_bold = "bold" in lowered or "black" in lowered or "heavy" in lowered or "semibold" in lowered
    is_italic = "italic" in lowered or "oblique" in lowered
    if "times" in lowered or "serif" in lowered or "georgia" in lowered or "garamond" in lowered:
        if is_bold and is_italic:
            return "tibi"
        if is_bold:
            return "tibo"
        if is_italic:
            return "tiit"
        return "tiro"
    if "courier" in lowered or "mono" in lowered or "consolas" in lowered or "menlo" in lowered:
        if is_bold and is_italic:
            return "cobi"
        if is_bold:
            return "cobo"
        if is_italic:
            return "coit"
        return "cour"
    if is_bold and is_italic:
        return "hebi"
    if is_bold:
        return "hebo"
    if is_italic:
        return "heit"
    return "helv"


def _int_to_rgb(value: int) -> tuple[float, float, float]:
    return (((value >> 16) & 255) / 255.0, ((value >> 8) & 255) / 255.0, (value & 255) / 255.0)


@operation("add_text")
def add_text(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    text = op.get("text") or op.get("replacement_text")
    if not text:
        raise EngineError("add_text requires 'text'", "invalid_operation")
    pages = _page_numbers(op, doc.page_count)
    rect = _rect_list([op["bbox"]])[0] if op.get("bbox") else None
    explicit_size = float(op["font_size"]) if op.get("font_size") else None
    color = parse_color(op.get("color"), (0.0, 0.0, 0.0))
    family, weight, italic = typography.normalize_family_and_weight(op.get("font"))
    font = typography.resolve_font(family=family, weight=weight, italic=italic, text=text)
    align = int(op.get("align", 0))
    op_id = op.get("id") or "add_text"
    overflows = 0
    failure_reasons: list[str] = []
    for number in pages:
        page = doc[number - 1]
        layout = _get_page_layout(page, number, context)
        font_key = typography.ensure_page_font(page, font)
        if rect is not None:
            _record_protected_touch(context, layout, rect, op_id, "add_text")
            resolved = resolve_permitted_region(layout, rect, explicit_bbox=[rect.x0, rect.y0, rect.x1, rect.y1])
            # Clamp to the explicit bbox (bounded by any table rules).
            bounds = (
                max(resolved.bounds[0], rect.x0),
                max(resolved.bounds[1], rect.y0),
                min(resolved.bounds[2], rect.x1),
                min(resolved.bounds[3], rect.y1),
            )
            if bounds[2] <= bounds[0] + 2.0 or bounds[3] <= bounds[1] + 2.0:
                bounds = (rect.x0, rect.y0, rect.x1, rect.y1)
            is_single = ("\n" not in text and (bounds[3] - bounds[1]) <= 22.0)
            container = LayoutContainer(
                id=f"p{number}-add-box",
                kind="table_cell" if resolved.kind == "table_cell" else "annotation",
                page=number,
                bounds=bounds,
                padding=LayoutPadding(top=0.5, right=1.0, bottom=0.5, left=1.0),
                single_line=is_single,
            )
            target_size = explicit_size if explicit_size is not None else round(min(18.0, max(5.5, rect.height * 0.85)), 1)
        else:
            container = LayoutContainer(
                id=f"p{number}-add-body",
                kind="page_body",
                page=number,
                bounds=(72.0, 72.0, max(80.0, page.rect.width - 72.0), max(80.0, page.rect.height - 72.0)),
                padding=LayoutPadding(top=2.0, right=2.0, bottom=2.0, left=2.0),
                single_line=False,
            )
            target_size = explicit_size if explicit_size is not None else 11.0

        fit = typography.fit_text_in_container(
            text,
            container=container,
            font=font,
            target_font_size=target_size,
            align=align,
            allow_shrink=(explicit_size is None and rect is not None),
            min_font_size=5.5,
            single_line=container.single_line,
        )
        context.setdefault("approved_edit_regions", {}).setdefault(number, []).append(
            [round(v, 2) for v in fit.box]
        )
        remaining = page.insert_textbox(fit.box, text, fontsize=fit.font_size, fontname=font_key, color=color, align=align)
        placed_ok = bool(fit.fits and remaining >= 0 and not fit.missing_glyphs)
        reason = fit.reason
        if remaining < 0 and not reason:
            reason = f"PyMuPDF insert_textbox overflowed (remaining={remaining:.2f})"
        if not placed_ok:
            overflows += 1
            if reason:
                failure_reasons.append(reason)
        _record_placement(context, {
            "op_id": op_id,
            "op_type": "add_text",
            "page": number,
            "text": text,
            "container_id": container.id,
            "container_kind": container.kind,
            "container_bounds": [round(v, 2) for v in container.bounds],
            "draw_box": [round(v, 2) for v in fit.box],
            "font_family": font.family,
            "font_weight": font.weight,
            "font_size": round(fit.font_size, 2),
            "target_font_size": round(target_size, 2),
            "fits": placed_ok,
            "remaining": round(float(remaining), 2),
            "wrapped": fit.wrapped,
            "missing_glyphs": fit.missing_glyphs,
            "reason": reason,
        })
    context["mutated"] = True
    return {
        "status": "warning" if overflows else "ok",
        "message": (
            f"Added text on {len(pages)} page(s) ({overflows} box(es) overflowed)"
            if overflows else f"Added text on {len(pages)} page(s)"
        ),
        "pages": pages,
        "details": {"text": text, "font": font.base14, "overflows": overflows, "reasons": failure_reasons},
    }


@operation("add_page_numbers")
def add_page_numbers(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    pages = _page_numbers(op, doc.page_count)
    if op.get("skip_first_page"):
        pages = [p for p in pages if p != 1]
    position = op.get("position", "bottom_center")
    start = int(op.get("start", 1))
    fontsize = float(op.get("font_size", 9))
    margin = float(op.get("margin", 28))
    template = op.get("format", "{page}")
    color = parse_color(op.get("color"), (0.3, 0.3, 0.3))
    total = doc.page_count
    op_id = op.get("id") or "add_page_numbers"
    overflows = 0
    for offset, number in enumerate(pages):
        page = doc[number - 1]
        label = template.replace("{page}", str(start + offset)).replace("{total}", str(total))
        font = typography.resolve_font(family="sans", weight="regular", text=label)
        font_key = typography.ensure_page_font(page, font)
        width = font.text_width(label, fontsize)
        y = (page.rect.height - margin) if "bottom" in position else margin
        if "left" in position:
            x = margin
        elif "right" in position:
            x = page.rect.width - margin - width
        else:
            x = (page.rect.width - width) / 2
        rc = page.insert_text((x, y), label, fontsize=fontsize, fontname=font_key, color=color)
        in_bounds = (x >= 2.0 and x + width <= page.rect.width - 2.0 and 2.0 <= y <= page.rect.height - 2.0 and rc >= 0)
        if not in_bounds:
            overflows += 1
        draw_box = [round(x, 2), round(y - fontsize, 2), round(x + width, 2), round(y + 2.0, 2)]
        context.setdefault("approved_edit_regions", {}).setdefault(number, []).append(draw_box)
        _record_placement(context, {
            "op_id": op_id,
            "op_type": "add_page_numbers",
            "page": number,
            "text": label,
            "container_id": f"p{number}-page-number",
            "container_kind": "footer" if "bottom" in position else "header",
            "container_bounds": [round(margin, 2), round(margin / 2.0, 2),
                                 round(page.rect.width - margin, 2), round(page.rect.height - margin / 2.0, 2)],
            "draw_box": draw_box,
            "font_family": font.family,
            "font_weight": font.weight,
            "font_size": round(fontsize, 2),
            "fits": in_bounds,
            "remaining": float(rc),
            "wrapped": False,
            "missing_glyphs": font.has_all_glyphs(label),
            "reason": None if in_bounds else "Page number falls outside printable page margins",
        })
    context["mutated"] = True
    return {"status": "warning" if overflows else "ok",
            "message": f"Numbered {len(pages)} page(s)" + (f" ({overflows} out of bounds)" if overflows else ""),
            "pages": pages,
            "details": {"position": position, "start": start, "overflows": overflows}}


@operation("add_watermark")
def add_watermark(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    text = op.get("text") or "DRAFT"
    pages = _page_numbers(op, doc.page_count)
    fontsize = float(op.get("font_size", 54))
    opacity = float(op.get("opacity", 0.18))
    rotation = float(op.get("rotation", 45))
    color = parse_color(op.get("color"), (0.6, 0.6, 0.6))
    font = typography.resolve_font(family="sans", weight="bold", text=text)
    for number in pages:
        page = doc[number - 1]
        writer = pymupdf.TextWriter(page.rect)
        width = font.text_width(text, fontsize)
        point = pymupdf.Point((page.rect.width - width) / 2, page.rect.height / 2)
        writer.append(point, text, font=font.pymupdf_font, fontsize=fontsize)
        morph = None
        if rotation:
            center = pymupdf.Point(page.rect.width / 2, page.rect.height / 2)
            morph = (center, pymupdf.Matrix(rotation))
        writer.write_text(page, color=color, opacity=opacity, morph=morph)
        context.setdefault("approved_edit_regions", {}).setdefault(number, []).append(
            [0.0, 0.0, round(page.rect.width, 2), round(page.rect.height, 2)]
        )
    context["mutated"] = True
    return {"status": "ok", "message": f"Watermarked {len(pages)} page(s)", "pages": pages,
            "details": {"text": text, "opacity": opacity}}


@operation("add_header_footer")
def add_header_footer(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    pages = _page_numbers(op, doc.page_count)
    header = op.get("header")
    footer = op.get("footer")
    if not header and not footer:
        raise EngineError("add_header_footer requires 'header' or 'footer'", "invalid_operation")
    fontsize = float(op.get("font_size", 9))
    color = parse_color(op.get("color"), (0.25, 0.25, 0.25))
    margin = float(op.get("margin", 24))
    op_id = op.get("id") or "add_header_footer"
    overflows = 0
    for number in pages:
        page = doc[number - 1]
        for kind, content, rect_coords in (
            ("header", header, (margin, max(4.0, margin - 6.0), page.rect.width - margin, margin + fontsize * 2.0)),
            ("footer", footer, (margin, page.rect.height - margin - fontsize * 1.6, page.rect.width - margin, page.rect.height - margin + 4.0)),
        ):
            if not content:
                continue
            font = typography.resolve_font(family="sans", weight="regular", text=content)
            font_key = typography.ensure_page_font(page, font)
            container = LayoutContainer(
                id=f"p{number}-{kind}",
                kind=kind,
                page=number,
                bounds=rect_coords,
                padding=LayoutPadding(0.5, 1.0, 0.5, 1.0),
                single_line=("\n" not in content),
            )
            fit = typography.fit_text_in_container(
                content,
                container=container,
                font=font,
                target_font_size=fontsize,
                align=0,
                allow_shrink=False,
                single_line=container.single_line,
            )
            remaining = page.insert_textbox(fit.box, content, fontsize=fit.font_size, fontname=font_key, color=color)
            ok = bool(fit.fits and remaining >= 0)
            if not ok:
                overflows += 1
            context.setdefault("approved_edit_regions", {}).setdefault(number, []).append(
                [round(v, 2) for v in fit.box]
            )
            _record_placement(context, {
                "op_id": op_id,
                "op_type": "add_header_footer",
                "page": number,
                "text": content,
                "container_id": container.id,
                "container_kind": kind,
                "container_bounds": [round(v, 2) for v in container.bounds],
                "draw_box": [round(v, 2) for v in fit.box],
                "font_family": font.family,
                "font_weight": font.weight,
                "font_size": round(fit.font_size, 2),
                "fits": ok,
                "remaining": round(float(remaining), 2),
                "wrapped": fit.wrapped,
                "missing_glyphs": fit.missing_glyphs,
                "reason": fit.reason if not ok else None,
            })
    context["mutated"] = True
    return {"status": "warning" if overflows else "ok",
            "message": f"Header/footer added on {len(pages)} page(s)" + (f" ({overflows} overflowed)" if overflows else ""),
            "pages": pages, "details": {"header": header, "footer": footer, "overflows": overflows}}


@operation("add_annotation")
def add_annotation(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    kind = op.get("annotation", "highlight")
    pages = _page_numbers(op, doc.page_count)
    target = (op.get("target_text") or "").strip()
    note = op.get("note", "")
    added = 0
    ocr_sidecar = context.get("ocr_sidecar") or {}
    for number in pages:
        page = doc[number - 1]
        rects = _rect_list([op["bbox"]]) if op.get("bbox") else []
        if not rects and target:
            found = locate_text(page, target, mode=op.get("match", "exact"),
                                language=context.get("ocr_language", "eng"),
                                precomputed_lines=ocr_sidecar.get(number))
            rects = _rect_list(found["rects"])
        for rect in rects:
            if kind == "highlight":
                page.add_highlight_annot(rect)
            elif kind == "underline":
                page.add_underline_annot(rect)
            else:
                annot = page.add_text_annot(rect.tl, note or op.get("text", "Note"))
                annot.set_info(title=op.get("author", "Aaira PDF Studio"))
            added += 1
    if added:
        context["mutated"] = True
    return {"status": "ok" if added else "warning",
            "message": f"Added {added} annotation(s)", "pages": pages,
            "details": {"annotation": kind, "count": added}}


# ---------------------------------------------------------------------------
# Page operations
# ---------------------------------------------------------------------------

@operation("rotate_pages")
def rotate_pages(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    angle = int(op.get("angle", 90)) % 360
    if angle % 90 != 0:
        raise EngineError("Rotation angle must be a multiple of 90", "invalid_operation")
    pages = _page_numbers(op, doc.page_count)
    resulting: dict[str, int] = {}
    for number in pages:
        page = doc[number - 1]
        new_angle = (page.rotation + angle) % 360
        page.set_rotation(new_angle)
        resulting[str(number)] = new_angle
    context["mutated"] = True
    return {"status": "ok", "message": f"Rotated {len(pages)} page(s) by {angle}°",
            "pages": pages, "details": {"angle": angle, "resulting_rotations": resulting}}


@operation("delete_pages")
def delete_pages(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    pages = _page_numbers(op, doc.page_count)
    if len(pages) >= doc.page_count:
        raise EngineError("Cannot delete every page of the document", "invalid_operation")
    for number in sorted(pages, reverse=True):
        doc.delete_page(number - 1)
    context["mutated"] = True
    return {"status": "ok", "message": f"Deleted {len(pages)} page(s)", "pages": pages,
            "details": {"deleted": pages}}


@operation("reorder_pages")
def reorder_pages(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    order = op.get("order")
    if not order or len(order) != doc.page_count or set(int(p) for p in order) != set(range(1, doc.page_count + 1)):
        raise EngineError(f"'order' must list all {doc.page_count} pages exactly once",
                          "invalid_operation")
    doc.select([int(p) - 1 for p in order])
    context["mutated"] = True
    return {"status": "ok", "message": "Pages reordered", "pages": list(order),
            "details": {"order": order}}


@operation("extract_pages", mutates=False)
def extract_pages(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    pages = _page_numbers(op, doc.page_count)
    output = _job_output_path(op, context, "extracted.pdf")
    new_doc = pymupdf.open()
    try:
        for number in pages:
            new_doc.insert_pdf(doc, from_page=number - 1, to_page=number - 1)
        new_doc.save(output, garbage=3, deflate=True)
    finally:
        new_doc.close()
    return {"status": "ok", "message": f"Extracted {len(pages)} page(s)",
            "pages": pages, "outputs": [output], "details": {"output": output}}


@operation("split_document", mutates=False)
def split_document(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    job_dir = sanitize_path(context["job_dir"])
    parts = op.get("parts") or []
    outputs = []
    if not parts:
        step = int(op.get("every", 1))
        if step <= 0:
            raise EngineError("split_document 'every' must be positive", "invalid_operation")
        parts = [list(range(i, min(i + step, doc.page_count + 1)))
                 for i in range(1, doc.page_count + 1, step)]
    for index, part in enumerate(parts, start=1):
        numbers = resolve_pages(part, doc.page_count)
        part_doc = pymupdf.open()
        try:
            for number in numbers:
                part_doc.insert_pdf(doc, from_page=number - 1, to_page=number - 1)
            path = str(job_dir / f"split-{index:02d}.pdf")
            part_doc.save(path, garbage=3, deflate=True)
            outputs.append(path)
        finally:
            part_doc.close()
    return {"status": "ok", "message": f"Split into {len(outputs)} document(s)",
            "pages": [], "outputs": outputs, "details": {"outputs": outputs}}


@operation("crop_pages")
def crop_pages(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    pages = _page_numbers(op, doc.page_count)
    margin = float(op.get("margin", 18))
    box = op.get("box")
    for number in pages:
        page = doc[number - 1]
        if box:
            rect = _rect_list([box])[0]
        else:
            rect = pymupdf.Rect(page.cropbox.x0 + margin, page.cropbox.y0 + margin,
                                page.cropbox.x1 - margin, page.cropbox.y1 - margin)
            if rect.width <= 0 or rect.height <= 0:
                raise EngineError(f"Crop margin {margin} pt exceeds page {number} dimensions",
                                  "invalid_rect")
        page.set_cropbox(rect)
    context["mutated"] = True
    return {"status": "ok", "message": f"Cropped {len(pages)} page(s)", "pages": pages,
            "details": {"margin": margin}}


@operation("merge_documents", mutates=False)
def merge_documents(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    files = op.get("files") or []
    if not files:
        raise EngineError("merge_documents requires 'files'", "invalid_operation")
    output = _job_output_path(op, context, "merged.pdf")
    target = pymupdf.open()
    try:
        target.insert_pdf(doc)
        for raw_path in files:
            safe_file = sanitize_path(raw_path)
            if not safe_file.is_file():
                raise EngineError(f"Merge source not found: {safe_file.name}", "file_not_found")
            other = pymupdf.open(str(safe_file))
            try:
                if other.needs_pass:
                    raise EngineError(f"Cannot merge encrypted PDF: {safe_file.name}",
                                      "encrypted_document")
                target.insert_pdf(other)
            finally:
                other.close()
        target.save(output, garbage=3, deflate=True)
    finally:
        target.close()
    return {"status": "ok", "message": f"Merged {len(files) + 1} documents", "pages": [],
            "outputs": [output], "details": {"output": output}}


# ---------------------------------------------------------------------------
# Metadata, forms, compression, OCR layer
# ---------------------------------------------------------------------------

@operation("update_metadata")
def update_metadata(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    metadata = dict(doc.metadata or {})
    for key in ("title", "author", "subject", "keywords", "creator", "producer"):
        if op.get(key) is not None:
            metadata[key] = str(op[key])
    metadata.setdefault("producer", "Aaira PDF Studio")
    doc.set_metadata(metadata)
    context["mutated"] = True
    return {"status": "ok", "message": "Metadata updated", "pages": [],
            "details": {"metadata": {k: v for k, v in metadata.items() if v}}}


@operation("fill_form")
def fill_form(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    values = op.get("fields") or {}
    if not isinstance(values, dict) or not values:
        raise EngineError("fill_form requires a 'fields' object", "invalid_operation")
    flatten = bool(op.get("flatten", False))
    filled = []
    for page in doc:
        for widget in page.widgets() or []:
            name = widget.field_name
            if name in values:
                widget.field_value = str(values[name])
                widget.update()
                filled.append(name)
    filled_set = set(filled)
    missing = [name for name in values if name not in filled_set]
    if filled:
        context["mutated"] = True
        if flatten and hasattr(doc, "bake"):
            doc.bake()
    return {"status": "ok" if filled else "warning",
            "message": f"Filled {len(filled)} form field(s)" + (" (flattened)" if flatten and filled else ""),
            "pages": [],
            "details": {"filled": filled, "missing": missing, "flattened": flatten}}


@operation("compress", mutates=False)
def compress(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    level = (op.get("level") or "lossless").lower()
    output = _job_output_path(op, context, "compressed.pdf")
    if level in ("screen", "ebook", "printer", "prepress"):
        gs = find_tool("gs")
        if not gs:
            return {"status": "warning", "pages": [],
                    "message": "Ghostscript is not installed; falling back to lossless object cleanup",
                    "details": {"hint": "brew install ghostscript", "level": "lossless"}}
        job_dir = sanitize_path(context["job_dir"])
        handle, tmp_source = tempfile.mkstemp(prefix="_compress_in_", suffix=".pdf", dir=str(job_dir))
        os.close(handle)
        try:
            doc.save(tmp_source, garbage=3, deflate=True)
            proc = run_tool([gs, "-sDEVICE=pdfwrite", "-dCompatibilityLevel=1.7",
                             f"-dPDFSETTINGS=/{level}", "-dNOPAUSE", "-dQUIET", "-dBATCH",
                             f"-sOutputFile={output}", tmp_source], timeout=600)
            if proc["exit_code"] != 0:
                raise EngineError("Ghostscript compression failed", "operation_failed",
                                  {"stderr": proc["stderr"][-2000:]})
        finally:
            try:
                os.unlink(tmp_source)
            except OSError:
                pass
        return {"status": "ok", "message": f"Compressed with Ghostscript ({level})",
                "pages": [], "outputs": [output], "details": {"level": level, "lossy": True}}

    context["save_options"].update({"garbage": 4, "deflate": True, "clean": True})
    if level == "balanced":
        quality = int(op.get("image_quality") or context.get("image_quality", 80))
        if hasattr(doc, "rewrite_images"):
            doc.rewrite_images(quality=quality)
        return {"status": "ok",
                "message": f"Compressed with object cleanup and JPEG image re-encoding (quality {quality})",
                "pages": [], "details": {"level": "balanced", "quality": quality, "lossy": True}}

    return {"status": "ok", "message": "Compressed with lossless object cleanup",
            "pages": [], "details": {"level": "lossless", "lossy": False}}


@operation("add_searchable_text", mutates=False)
def add_searchable_text(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    tool = find_tool("ocrmypdf")
    output = _job_output_path(op, context, "searchable.pdf")
    if not tool:
        return {"status": "warning", "pages": [],
                "message": "OCRmyPDF is not installed; searchable PDF layer was skipped",
                "details": {"hint": "brew install ocrmypdf"}}
    language = op.get("language") or context.get("ocr_language", "eng")
    tmp_source: str | None = None
    source = context.get("source_path")
    try:
        if context.get("mutated") or not source:
            job_dir = sanitize_path(context["job_dir"])
            handle, tmp_source = tempfile.mkstemp(prefix="_ocr_in_", suffix=".pdf", dir=str(job_dir))
            os.close(handle)
            doc.save(tmp_source, garbage=3, deflate=True)
            source = tmp_source
        proc = run_tool([tool, "--skip-text", "--output-type", "pdf", "-l", language,
                         source, output], timeout=1800)
        if proc["exit_code"] != 0:
            raise EngineError("OCRmyPDF failed", "operation_failed",
                              {"stderr": proc["stderr"][-2000:]})
    finally:
        if tmp_source:
            try:
                os.unlink(tmp_source)
            except OSError:
                pass
    return {"status": "ok", "message": "Searchable text layer created", "pages": [],
            "outputs": [output], "details": {"language": language}}


# ---------------------------------------------------------------------------
# Extraction, financial & corrected draft operations
# ---------------------------------------------------------------------------

@operation("extract_text", mutates=False)
def extract_text_op(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    pages = _page_numbers(op, doc.page_count)
    extracted = [{"page": n, "text": doc[n - 1].get_text("text")} for n in pages]
    out_path = _job_output_path(op, context, "extracted-text.json")
    Path(out_path).write_text(json.dumps({"pages": extracted}, ensure_ascii=False, indent=2),
                              encoding="utf-8")
    total_chars = sum(len(item["text"]) for item in extracted)
    return {"status": "ok",
            "message": f"Extracted {total_chars} characters from {len(pages)} page(s)",
            "pages": pages, "outputs": [out_path],
            "details": {"characters": total_chars, "output": out_path}}


@operation("extract_tables", mutates=False)
def extract_tables_op(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    import pdfplumber

    source = context.get("source_path")
    if not source:
        raise EngineError("Source PDF path unavailable for table extraction", "invalid_operation")
    pages = _page_numbers(op, doc.page_count)
    tables = []
    with pdfplumber.open(source) as pdf:
        for number in pages:
            page = pdf.pages[number - 1]
            for table_index, table in enumerate(page.extract_tables() or [], start=1):
                tables.append({
                    "page": number,
                    "table": table_index,
                    "rows": len(table),
                    "columns": max((len(row) for row in table), default=0),
                    "data": [[(cell or "").strip() for cell in row] for row in table],
                })
    out_path = _job_output_path(op, context, "extracted-tables.json")
    Path(out_path).write_text(json.dumps({"tables": tables, "count": len(tables)},
                                         ensure_ascii=False, indent=2), encoding="utf-8")
    return {"status": "ok" if tables else "warning",
            "message": f"Extracted {len(tables)} table(s) from {len(pages)} page(s)",
            "pages": pages, "outputs": [out_path],
            "details": {"count": len(tables), "tables": tables[:20], "output": out_path}}


@operation("run_ocr", mutates=False)
def run_ocr_op(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    pages = _page_numbers(op, doc.page_count)
    dpi = int(op.get("dpi", 300))
    language = op.get("language") or context.get("ocr_language", "eng")
    preprocess = op.get("preprocess") or context.get("ocr_preprocess")
    out_pages = []
    for number in pages:
        lines = ocr_page_lines(doc[number - 1], dpi=dpi, language=language, preprocess=preprocess)
        out_pages.append({
            "page": number,
            "text": "\n".join(line["text"] for line in lines),
            "lines": lines,
        })
    out_path = _job_output_path(op, context, "ocr-output.json")
    Path(out_path).write_text(json.dumps({"pages": out_pages}, ensure_ascii=False, indent=2),
                              encoding="utf-8")
    return {"status": "ok",
            "message": f"OCR completed on {len(pages)} page(s)",
            "pages": pages, "outputs": [out_path], "details": {"output": out_path}}


@operation("recalculate_totals", mutates=False)
def recalculate_totals(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    """Record a deterministic calculation; page edits are separate operations."""
    from calculations import calculate_document

    try:
        calculation = calculate_document(op.get("calculation") or op)
    except ValueError as exc:
        raise EngineError(str(exc), "invalid_calculation") from exc
    return {"status": "ok" if calculation.get("reconciles", True) else "warning",
            "message": f"Totals recalculated deterministically ({calculation['grand_total_formatted']} {calculation['currency']})",
            "pages": [], "details": {"calculation": calculation}, "requires_review": True}


@operation("convert_amount_to_words", mutates=False)
def convert_amount_to_words(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    from calculations import amount_in_words, format_indian, format_international

    amount = op.get("amount")
    if amount is None:
        raise EngineError("convert_amount_to_words requires 'amount'", "invalid_operation")
    currency = (op.get("currency") or "INR").upper()
    system = op.get("system")
    words = amount_in_words(amount, currency=currency, system=system)
    formatted = (format_indian(amount) if (system == "indian" or (not system and currency == "INR"))
                 else format_international(amount))
    return {"status": "ok",
            "message": f"{formatted} {currency} → {words}",
            "pages": [],
            "details": {"amount": str(amount), "currency": currency,
                        "formatted": formatted, "words": words}}


@operation("generate_corrected_draft", mutates=False)
def generate_corrected_draft(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    """Generate a transparent, unsigned revision draft PDF using ReportLab.

    Never copies existing cryptographic signatures, visual signatures, or stamps.
    """
    from calculations import calculate_document
    from table_layout import build_corrected_draft_pdf

    output = _job_output_path(op, context, "corrected-revision-draft.pdf")
    title = str(op.get("title") or "Corrected Revision Draft")
    subtitle = str(op.get("subtitle") or "Prepared for review and fresh authorisation — unsigned draft")
    notes = str(op.get("notes") or "")
    calc_input = op.get("calculation") or ({"items": op["items"], "currency": op.get("currency", "INR")}
                                           if op.get("items") else None)
    calc = calculate_document(calc_input) if calc_input else None

    source_signed = bool(doc.get_sigflags() and doc.get_sigflags() > 0)
    has_visual_marks = any(
        region.kind != "cryptographic_signature"
        for layout in (context.get("pre_edit_layouts") or {}).values()
        for region in layout.protected_regions
    )
    layout_meta = build_corrected_draft_pdf(
        output_path=output,
        title=title,
        subtitle=subtitle,
        notes=notes,
        calc=calc,
        source_page_count=doc.page_count,
        source_signed=source_signed,
        source_has_visual_marks=has_visual_marks,
    )
    return {
        "status": "ok",
        "message": "Generated unsigned corrected revision draft PDF",
        "pages": [],
        "outputs": [output],
        "details": {"output": output, "calculation": calc, "layout": layout_meta},
        "requires_review": True,
    }


REGISTRY_METADATA = {
    "remove_text": {
        "mutating": True, "requires_text_layer": False,
        "params": ["pages", "target_text", "match", "padding", "fill", "pixel_redaction"],
        "required_params": ["pages", "target_text"],
        "required_dependencies": ["pymupdf"],
        "supported_pdf_types": ["text", "hybrid", "scanned"],
        "verification": "Confirm target text is absent via native search and OCR on modified pages.",
    },
    "redact_region": {
        "mutating": True, "requires_text_layer": False,
        "params": ["pages", "bbox", "fill", "pixel_redaction"],
        "required_params": ["pages", "bbox"],
        "required_dependencies": ["pymupdf"],
        "supported_pdf_types": ["text", "hybrid", "scanned"],
        "verification": "Confirm underlying content/pixels are permanently removed in bbox.",
    },
    "replace_text": {
        "mutating": True, "requires_text_layer": False,
        "params": ["page", "target_text", "replacement_text", "match", "font", "font_size", "text_color", "fill", "align"],
        "required_params": ["page", "target_text", "replacement_text"],
        "required_dependencies": ["pymupdf"],
        "supported_pdf_types": ["text", "hybrid", "scanned"],
        "verification": "Confirm target text is absent and replacement text is present without clipping.",
    },
    "add_text": {
        "mutating": True, "requires_text_layer": False,
        "params": ["pages", "text", "bbox", "font", "font_size", "color", "align"],
        "required_params": ["pages", "text"],
        "required_dependencies": ["pymupdf"],
        "supported_pdf_types": ["text", "hybrid", "scanned", "empty"],
        "verification": "Confirm inserted text appears on targeted pages.",
    },
    "add_page_numbers": {
        "mutating": True, "requires_text_layer": False,
        "params": ["pages", "position", "start", "format", "font_size", "margin", "color", "skip_first_page"],
        "required_params": ["pages"],
        "required_dependencies": ["pymupdf"],
        "supported_pdf_types": ["text", "hybrid", "scanned"],
        "verification": "Confirm page count unchanged and pages render cleanly.",
    },
    "add_watermark": {
        "mutating": True, "requires_text_layer": False,
        "params": ["pages", "text", "opacity", "rotation", "font_size", "color"],
        "required_params": ["pages", "text"],
        "required_dependencies": ["pymupdf"],
        "supported_pdf_types": ["text", "hybrid", "scanned"],
        "verification": "Confirm watermark text appears on targeted pages.",
    },
    "add_header_footer": {
        "mutating": True, "requires_text_layer": False,
        "params": ["pages", "header", "footer", "font_size", "color", "margin"],
        "required_params": ["pages"],
        "required_dependencies": ["pymupdf"],
        "supported_pdf_types": ["text", "hybrid", "scanned"],
        "verification": "Confirm header/footer text appears on targeted pages.",
    },
    "add_annotation": {
        "mutating": True, "requires_text_layer": False,
        "params": ["pages", "annotation", "target_text", "match", "bbox", "note", "author"],
        "required_params": ["pages"],
        "required_dependencies": ["pymupdf"],
        "supported_pdf_types": ["text", "hybrid", "scanned"],
        "verification": "Confirm annotation count increased and pages render.",
    },
    "rotate_pages": {
        "mutating": True, "requires_text_layer": False,
        "params": ["pages", "angle"],
        "required_params": ["pages", "angle"],
        "required_dependencies": ["pymupdf"],
        "supported_pdf_types": ["text", "hybrid", "scanned", "empty"],
        "verification": "Confirm cumulative final rotation angle on every rotated page.",
    },
    "delete_pages": {
        "mutating": True, "requires_text_layer": False,
        "params": ["pages"],
        "required_params": ["pages"],
        "required_dependencies": ["pymupdf"],
        "supported_pdf_types": ["text", "hybrid", "scanned", "empty"],
        "verification": "Confirm resulting page count matches original minus deleted pages.",
    },
    "reorder_pages": {
        "mutating": True, "requires_text_layer": False,
        "params": ["order"],
        "required_params": ["order"],
        "required_dependencies": ["pymupdf"],
        "supported_pdf_types": ["text", "hybrid", "scanned", "empty"],
        "verification": "Confirm resulting page count equals original and all pages render.",
    },
    "extract_pages": {
        "mutating": False, "requires_text_layer": False,
        "params": ["pages"],
        "required_params": ["pages"],
        "required_dependencies": ["pymupdf"],
        "supported_pdf_types": ["text", "hybrid", "scanned", "empty"],
        "verification": "Confirm extracted side-output PDF contains the requested page count.",
    },
    "split_document": {
        "mutating": False, "requires_text_layer": False,
        "params": ["parts", "every"],
        "required_params": [],
        "required_dependencies": ["pymupdf"],
        "supported_pdf_types": ["text", "hybrid", "scanned", "empty"],
        "verification": "Confirm split side-output PDFs exist inside the job folder.",
    },
    "crop_pages": {
        "mutating": True, "requires_text_layer": False,
        "params": ["pages", "margin", "box"],
        "required_params": ["pages"],
        "required_dependencies": ["pymupdf"],
        "supported_pdf_types": ["text", "hybrid", "scanned"],
        "verification": "Confirm updated crop boxes stay positive and render cleanly.",
    },
    "merge_documents": {
        "mutating": False, "requires_text_layer": False,
        "params": ["files"],
        "required_params": ["files"],
        "required_dependencies": ["pymupdf"],
        "supported_pdf_types": ["text", "hybrid", "scanned", "empty"],
        "verification": "Confirm merged side-output PDF contains combined page count (UI-initiated only).",
    },
    "update_metadata": {
        "mutating": True, "requires_text_layer": False,
        "params": ["title", "author", "subject", "keywords", "creator", "producer"],
        "required_params": [],
        "required_dependencies": ["pymupdf"],
        "supported_pdf_types": ["text", "hybrid", "scanned", "empty"],
        "verification": "Confirm metadata keys are written cleanly without corrupting structure.",
    },
    "fill_form": {
        "mutating": True, "requires_text_layer": False,
        "params": ["fields", "flatten"],
        "required_params": ["fields"],
        "required_dependencies": ["pymupdf"],
        "supported_pdf_types": ["text", "hybrid"],
        "verification": "Confirm targeted AcroForm widgets updated and remain editable unless flattened.",
    },
    "compress": {
        "mutating": False, "requires_text_layer": False,
        "params": ["level", "image_quality"],
        "required_params": [],
        "required_dependencies": ["pymupdf"],
        "supported_pdf_types": ["text", "hybrid", "scanned"],
        "verification": "Confirm compressed output opens and passes QPDF check.",
    },
    "add_searchable_text": {
        "mutating": False, "requires_text_layer": False,
        "params": ["language"],
        "required_params": [],
        "required_dependencies": ["ocrmypdf"],
        "supported_pdf_types": ["scanned", "hybrid"],
        "verification": "Confirm searchable side-output PDF is generated when OCRmyPDF is installed.",
    },
    "recalculate_totals": {
        "mutating": False, "requires_text_layer": False,
        "params": ["calculation"],
        "required_params": ["calculation"],
        "required_dependencies": ["python"],
        "supported_pdf_types": ["text", "hybrid", "scanned"],
        "verification": "Confirm Decimal subtotal + tax + round_off reconciles with grand_total.",
    },
    "convert_amount_to_words": {
        "mutating": False, "requires_text_layer": False,
        "params": ["amount", "currency", "system"],
        "required_params": ["amount"],
        "required_dependencies": ["python"],
        "supported_pdf_types": ["text", "hybrid", "scanned"],
        "verification": "Confirm deterministic formatted amount and words string.",
    },
    "extract_text": {
        "mutating": False, "requires_text_layer": False,
        "params": ["pages"],
        "required_params": [],
        "required_dependencies": ["pymupdf"],
        "supported_pdf_types": ["text", "hybrid"],
        "verification": "Confirm extracted-text.json side output is written.",
    },
    "extract_tables": {
        "mutating": False, "requires_text_layer": False,
        "params": ["pages"],
        "required_params": [],
        "required_dependencies": ["pdfplumber"],
        "supported_pdf_types": ["text", "hybrid"],
        "verification": "Confirm extracted-tables.json side output is written.",
    },
    "run_ocr": {
        "mutating": False, "requires_text_layer": False,
        "params": ["pages", "dpi", "language", "preprocess"],
        "required_params": [],
        "required_dependencies": ["tesseract"],
        "supported_pdf_types": ["scanned", "hybrid"],
        "verification": "Confirm ocr-output.json side output is written with word confidences.",
    },
    "generate_corrected_draft": {
        "mutating": False, "requires_text_layer": False,
        "params": ["title", "subtitle", "notes", "calculation", "items", "currency"],
        "required_params": [],
        "required_dependencies": ["reportlab"],
        "supported_pdf_types": ["text", "hybrid", "scanned"],
        "verification": "Confirm unsigned revision draft PDF is created without copied signatures.",
    },
}


def execute_operation(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    op_type = op.get("type")
    if op_type not in OPERATIONS:
        raise EngineError(f"Unknown operation type: {op_type!r}", "unknown_operation",
                          {"type": op_type})
    entry = OPERATIONS[op_type]
    result = entry["handler"](doc, op, context)
    result.setdefault("status", "ok")
    result["type"] = op_type
    result["id"] = op.get("id")
    if result.get("status") == "warning" and op.get("requires_review"):
        result["requires_review"] = True
    return result


def catalog() -> dict:
    return {
        "operations": [
            {"type": name, **meta}
            for name, meta in REGISTRY_METADATA.items()
        ],
        "ocr_available": ocr_available(),
        "ghostscript_available": find_tool("gs") is not None,
        "ocrmypdf_available": find_tool("ocrmypdf") is not None,
    }
