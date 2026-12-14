"""Typed operation registry for deterministic PDF modification.

Every operation is implemented explicitly. Nothing here evaluates model output
as code; the caller passes a validated plan whose operations are looked up by
type in ``OPERATIONS``.
"""

from __future__ import annotations

import os
import re
import shutil
import tempfile
from decimal import Decimal

import pymupdf

from common import EngineError, find_tool, parse_color, resolve_pages, run_tool
from ocr_engine import locate_text, ocr_available

# ---------------------------------------------------------------------------
# Registry metadata (also mirrored by the Swift OperationCatalog)
# ---------------------------------------------------------------------------

OPERATIONS: dict[str, dict] = {}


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


def _rect_list(values) -> list[pymupdf.Rect]:
    rects = []
    for value in values or []:
        if isinstance(value, dict):
            value = [value.get("x0"), value.get("y0"), value.get("x1"), value.get("y1")]
        if not isinstance(value, (list, tuple)) or len(value) != 4:
            raise EngineError(f"Invalid rectangle: {value!r}", "invalid_rect")
        rects.append(pymupdf.Rect(*[float(v) for v in value]))
    return rects


def _page_numbers(op: dict, page_count: int) -> list[int]:
    if "pages" in op:
        return resolve_pages(op["pages"], page_count)
    if "page" in op:
        return resolve_pages(op["page"], page_count)
    return list(range(1, page_count + 1))


def _is_scanned(page: pymupdf.Page) -> bool:
    return not page.get_text("text").strip() and len(page.get_image_info()) > 0


# ---------------------------------------------------------------------------
# Text operations
# ---------------------------------------------------------------------------

def redact_rects(page: pymupdf.Page, rects: list[pymupdf.Rect], fill=(1.0, 1.0, 1.0),
                 pixel_redaction: bool = True) -> None:
    for rect in rects:
        page.add_redact_annot(rect, fill=fill)
    images = pymupdf.PDF_REDACT_IMAGE_PIXELS if pixel_redaction else pymupdf.PDF_REDACT_IMAGE_NONE
    page.apply_redactions(images=images)


@operation("remove_text")
def remove_text(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    target = (op.get("target_text") or "").strip()
    if not target:
        raise EngineError("remove_text requires 'target_text'", "invalid_operation")
    mode = op.get("match", "exact")
    padding = float(op.get("padding", 2.0))
    fill = parse_color(op.get("fill"), (1.0, 1.0, 1.0))
    language = op.get("ocr_language") or context.get("ocr_language", "eng")
    pages = _page_numbers(op, doc.page_count)
    results = []

    for number in pages:
        page = doc[number - 1]
        found = locate_text(page, target, mode=mode, padding=padding, language=language)
        if not found["rects"]:
            results.append({
                "page": number, "removed": 0, "source": found["source"],
                "warning": "Target text not found on this page",
            })
            continue
        rects = _rect_list(found["rects"])
        pixel = _is_scanned(page) or bool(op.get("pixel_redaction", False))
        redact_rects(page, rects, fill=fill, pixel_redaction=pixel)
        if pixel:
            context["rewrote_images"] = True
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


@operation("replace_text", requires_text=True)
def replace_text(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    target = (op.get("target_text") or "").strip()
    replacement = op.get("replacement_text", "")
    if not target:
        raise EngineError("replace_text requires 'target_text'", "invalid_operation")
    pages = _page_numbers(op, doc.page_count)
    results = []

    for number in pages:
        page = doc[number - 1]
        if not page.get_text("text").strip():
            results.append({"page": number, "replaced": 0,
                            "warning": "Page has no text layer; use remove_text + add_text",
                            "page_has_text": False})
            continue

        attributes = _find_span_attributes(page, target)
        found = locate_text(page, target, mode=op.get("match", "exact"),
                            padding=float(op.get("padding", 0.5)))
        rects = _rect_list(found["rects"])
        if not rects:
            results.append({"page": number, "replaced": 0, "warning": "Target text not found"})
            continue

        for rect in rects:
            page.add_redact_annot(rect, fill=parse_color(op.get("fill"), (1.0, 1.0, 1.0)))
        page.apply_redactions(images=pymupdf.PDF_REDACT_IMAGE_NONE)

        fontsize = float(op.get("font_size") or attributes.get("size") or 10.0)
        color = parse_color(op.get("text_color"), attributes.get("color", (0.0, 0.0, 0.0)))
        fontname = op.get("font") or attributes.get("font", "helv")
        if fontname not in ("helv", "tiro", "cour", "helv-bold", "tiro-bold"):
            fontname = "helv"
        for rect in rects:
            box = pymupdf.Rect(rect.x0 - 2, rect.y0 - 2, rect.x1 + 2, rect.y1 + 2)
            page.insert_textbox(box, replacement, fontsize=fontsize, fontname=fontname,
                                color=color, align=0)
        results.append({"page": number, "replaced": len(rects),
                        "font": fontname, "font_size": fontsize})

    total = sum(item.get("replaced", 0) for item in results)
    return {
        "status": "ok" if total else "warning",
        "message": f"Replaced {total} occurrence(s)",
        "pages": [r["page"] for r in results if r.get("replaced")],
        "details": {"target": target, "replacement": replacement, "pages": results},
    }


def _find_span_attributes(page: pymupdf.Page, target: str) -> dict:
    attributes: dict = {}
    try:
        page_dict = page.get_text("dict")
    except Exception:
        return attributes
    needle = target.lower()
    for block in page_dict.get("blocks", []):
        for line in block.get("lines", []):
            for span in line.get("spans", []):
                if needle in span.get("text", "").lower():
                    attributes = {
                        "size": span.get("size"),
                        "font": _map_font(span.get("font", "")),
                        "color": _int_to_rgb(span.get("color", 0)),
                    }
                    return attributes
    return attributes


def _map_font(name: str) -> str:
    lowered = (name or "").lower()
    if "bold" in lowered and ("times" in lowered or "serif" in lowered):
        return "tiro-bold"
    if "bold" in lowered:
        return "helv-bold"
    if "times" in lowered or "serif" in lowered:
        return "tiro"
    if "courier" in lowered or "mono" in lowered:
        return "cour"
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
    fontsize = float(op.get("font_size", 11))
    color = parse_color(op.get("color"), (0.0, 0.0, 0.0))
    fontname = op.get("font", "helv") if op.get("font") in ("helv", "tiro", "cour") else "helv"
    for number in pages:
        page = doc[number - 1]
        box = rect or pymupdf.Rect(72, 72, page.rect.width - 72, page.rect.height - 72)
        if box.y1 - box.y0 < fontsize * 1.4:
            box = pymupdf.Rect(box.x0, box.y0, box.x1, box.y0 + fontsize * 1.8)
        page.insert_textbox(box, text, fontsize=fontsize, fontname=fontname, color=color,
                            align=float(op.get("align", 0)))
    return {"status": "ok", "message": f"Added text on {len(pages)} page(s)", "pages": pages,
            "details": {"text": text}}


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
    for offset, number in enumerate(pages):
        page = doc[number - 1]
        label = template.replace("{page}", str(start + offset)).replace("{total}", str(total))
        width = pymupdf.get_text_length(label, fontname="helv", fontsize=fontsize)
        if "bottom" in position:
            y = page.rect.height - margin
        else:
            y = margin
        if "left" in position:
            x = margin
        elif "right" in position:
            x = page.rect.width - margin - width
        else:
            x = (page.rect.width - width) / 2
        page.insert_text((x, y), label, fontsize=fontsize, fontname="helv", color=color)
    return {"status": "ok", "message": f"Numbered {len(pages)} page(s)", "pages": pages,
            "details": {"position": position, "start": start}}


@operation("add_watermark")
def add_watermark(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    text = op.get("text") or "DRAFT"
    pages = _page_numbers(op, doc.page_count)
    fontsize = float(op.get("font_size", 54))
    opacity = float(op.get("opacity", 0.18))
    rotation = float(op.get("rotation", 45))
    color = parse_color(op.get("color"), (0.6, 0.6, 0.6))
    for number in pages:
        page = doc[number - 1]
        writer = pymupdf.TextWriter(page.rect)
        width = pymupdf.get_text_length(text, fontname="helv", fontsize=fontsize)
        point = pymupdf.Point((page.rect.width - width) / 2, page.rect.height / 2)
        writer.append(point, text, fontsize=fontsize)
        morph = None
        if rotation:
            center = pymupdf.Point(page.rect.width / 2, page.rect.height / 2)
            morph = (center, pymupdf.Matrix(rotation))
        writer.write_text(page, color=color, opacity=opacity, morph=morph)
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
    for number in pages:
        page = doc[number - 1]
        if header:
            page.insert_textbox(pymupdf.Rect(margin, margin - 6, page.rect.width - margin,
                                             margin + fontsize * 2),
                                header, fontsize=fontsize, fontname="helv", color=color)
        if footer:
            page.insert_textbox(pymupdf.Rect(margin, page.rect.height - margin - fontsize * 1.4,
                                             page.rect.width - margin, page.rect.height - margin + 4),
                                footer, fontsize=fontsize, fontname="helv", color=color)
    return {"status": "ok", "message": f"Header/footer added on {len(pages)} page(s)",
            "pages": pages, "details": {"header": header, "footer": footer}}


@operation("add_annotation")
def add_annotation(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    kind = op.get("annotation", "highlight")
    pages = _page_numbers(op, doc.page_count)
    target = (op.get("target_text") or "").strip()
    note = op.get("note", "")
    added = 0
    for number in pages:
        page = doc[number - 1]
        rects = _rect_list([op["bbox"]]) if op.get("bbox") else []
        if not rects and target:
            found = locate_text(page, target, mode=op.get("match", "exact"))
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
    return {"status": "ok" if added else "warning",
            "message": f"Added {added} annotation(s)", "pages": pages,
            "details": {"annotation": kind}}


# ---------------------------------------------------------------------------
# Page operations
# ---------------------------------------------------------------------------

@operation("rotate_pages")
def rotate_pages(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    angle = int(op.get("angle", 90)) % 360
    if angle % 90 != 0:
        raise EngineError("Rotation angle must be a multiple of 90", "invalid_operation")
    pages = _page_numbers(op, doc.page_count)
    for number in pages:
        page = doc[number - 1]
        page.set_rotation((page.rotation + angle) % 360)
    return {"status": "ok", "message": f"Rotated {len(pages)} page(s) by {angle}°",
            "pages": pages, "details": {"angle": angle}}


@operation("delete_pages")
def delete_pages(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    pages = _page_numbers(op, doc.page_count)
    if len(pages) >= doc.page_count:
        raise EngineError("Cannot delete every page of the document", "invalid_operation")
    for number in sorted(pages, reverse=True):
        doc.delete_page(number - 1)
    return {"status": "ok", "message": f"Deleted {len(pages)} page(s)", "pages": pages,
            "details": {"deleted": pages}}


@operation("reorder_pages")
def reorder_pages(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    order = op.get("order")
    if not order or len(order) != doc.page_count:
        raise EngineError(f"'order' must list all {doc.page_count} pages exactly once",
                          "invalid_operation")
    doc.select([int(p) - 1 for p in order])
    return {"status": "ok", "message": "Pages reordered", "pages": list(order),
            "details": {"order": order}}


@operation("extract_pages")
def extract_pages(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    pages = _page_numbers(op, doc.page_count)
    output = op.get("output") or os.path.join(context["job_dir"], "extracted.pdf")
    new_doc = pymupdf.open()
    try:
        for number in pages:
            new_doc.insert_pdf(doc, from_page=number - 1, to_page=number - 1)
        new_doc.save(output, garbage=3, deflate=True)
    finally:
        new_doc.close()
    return {"status": "ok", "message": f"Extracted {len(pages)} page(s)",
            "pages": pages, "outputs": [output], "details": {"output": output}}


@operation("split_document")
def split_document(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    parts = op.get("parts") or []
    outputs = []
    if not parts:
        step = int(op.get("every", 1))
        parts = [list(range(i, min(i + step, doc.page_count + 1)))
                 for i in range(1, doc.page_count + 1, step)]
    for index, part in enumerate(parts, start=1):
        numbers = resolve_pages(part, doc.page_count)
        part_doc = pymupdf.open()
        try:
            for number in numbers:
                part_doc.insert_pdf(doc, from_page=number - 1, to_page=number - 1)
            path = os.path.join(context["job_dir"], f"split-{index:02d}.pdf")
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
            rect = pymupdf.Rect(*[float(v) for v in box])
        else:
            rect = pymupdf.Rect(page.cropbox.x0 + margin, page.cropbox.y0 + margin,
                                page.cropbox.x1 - margin, page.cropbox.y1 - margin)
        page.set_cropbox(rect)
    return {"status": "ok", "message": f"Cropped {len(pages)} page(s)", "pages": pages,
            "details": {"margin": margin}}


@operation("merge_documents")
def merge_documents(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    files = op.get("files") or []
    if not files:
        raise EngineError("merge_documents requires 'files'", "invalid_operation")
    output = op.get("output") or os.path.join(context["job_dir"], "merged.pdf")
    target = pymupdf.open()
    try:
        target.insert_pdf(doc)
        for path in files:
            if not os.path.isfile(path):
                raise EngineError(f"Merge source not found: {path}", "file_not_found")
            other = pymupdf.open(path)
            target.insert_pdf(other)
            other.close()
        target.save(output, garbage=3, deflate=True)
    finally:
        target.close()
    return {"status": "ok", "message": f"Merged {len(files) + 1} documents", "pages": [],
            "outputs": [output], "details": {"output": output}}


# ---------------------------------------------------------------------------
# Metadata, forms, compression
# ---------------------------------------------------------------------------

@operation("update_metadata")
def update_metadata(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    metadata = dict(doc.metadata or {})
    for key in ("title", "author", "subject", "keywords", "creator", "producer"):
        if op.get(key) is not None:
            metadata[key] = str(op[key])
    metadata.setdefault("producer", "Aaira PDF Studio")
    doc.set_metadata(metadata)
    return {"status": "ok", "message": "Metadata updated", "pages": [],
            "details": {"metadata": {k: v for k, v in metadata.items() if v}}}


@operation("fill_form")
def fill_form(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    values = op.get("fields") or {}
    if not isinstance(values, dict) or not values:
        raise EngineError("fill_form requires a 'fields' object", "invalid_operation")
    filled = []
    missing = []
    try:
        widgets = list(doc.widgets() or [])
    except Exception:
        widgets = []
    for widget in widgets:
        name = widget.field_name
        if name in values:
            widget.field_value = str(values[name])
            widget.update()
            filled.append(name)
    filled_set = set(filled)
    missing = [name for name in values if name not in filled_set]
    doc.bake() if hasattr(doc, "bake") else None
    return {"status": "ok" if filled else "warning",
            "message": f"Filled {len(filled)} form field(s)", "pages": [],
            "details": {"filled": filled, "missing": missing}}


@operation("compress")
def compress(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    level = op.get("level", "balanced")
    output = op.get("output") or os.path.join(context["job_dir"], "compressed.pdf")
    if level in ("screen", "ebook", "printer", "prepress") and find_tool("gs"):
        tmp_source = os.path.join(context["job_dir"], "_compress_input.pdf")
        doc.save(tmp_source, garbage=3, deflate=True)
        proc = run_tool([find_tool("gs"), "-sDEVICE=pdfwrite", "-dCompatibilityLevel=1.7",
                         f"-dPDFSETTINGS=/{level}", "-dNOPAUSE", "-dQUIET", "-dBATCH",
                         f"-sOutputFile={output}", tmp_source], timeout=600)
        if proc["exit_code"] != 0:
            raise EngineError("Ghostscript compression failed", "operation_failed",
                              {"stderr": proc["stderr"][-2000:]})
        return {"status": "ok", "message": f"Compressed with Ghostscript ({level})",
                "pages": [], "outputs": [output], "details": {"level": level}}
    context["save_options"].update({"garbage": 4, "deflate": True, "clean": True})
    if hasattr(doc, "rewrite_images"):
        try:
            doc.rewrite_images(quality=80)
        except Exception:
            pass
    return {"status": "ok", "message": "Compressed with lossless object cleanup",
            "pages": [], "details": {"level": "lossless"}}


@operation("add_searchable_text")
def add_searchable_text(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    tool = find_tool("ocrmypdf")
    source = context.get("source_path")
    output = op.get("output") or os.path.join(context["job_dir"], "searchable.pdf")
    if not tool:
        return {"status": "warning", "pages": [],
                "message": "OCRmyPDF is not installed; searchable PDF layer was skipped",
                "details": {"hint": "brew install ocrmypdf"}}
    language = op.get("language", "eng")
    proc = run_tool([tool, "--skip-text", "--output-type", "pdf", "-l", language,
                     source, output], timeout=1800)
    if proc["exit_code"] != 0:
        raise EngineError("OCRmyPDF failed", "operation_failed",
                          {"stderr": proc["stderr"][-2000:]})
    return {"status": "ok", "message": "Searchable text layer created", "pages": [],
            "outputs": [output], "details": {"language": language}}


@operation("recalculate_totals")
def recalculate_totals(doc: pymupdf.Document, op: dict, context: dict) -> dict:
    """Record a deterministic calculation; page edits are separate operations."""
    from calculations import calculate_document

    calculation = calculate_document(op.get("calculation") or op)
    return {"status": "ok", "message": "Totals recalculated deterministically",
            "pages": [], "details": {"calculation": calculation}, "requires_review": True}


REGISTRY_METADATA = {
    "remove_text": {"mutating": True, "params": ["pages", "target_text", "match", "padding", "fill"]},
    "replace_text": {"mutating": True, "params": ["page", "target_text", "replacement_text", "font_size"]},
    "add_text": {"mutating": True, "params": ["pages", "text", "bbox", "font_size", "color"]},
    "add_page_numbers": {"mutating": True, "params": ["pages", "position", "start", "format", "skip_first_page"]},
    "add_watermark": {"mutating": True, "params": ["pages", "text", "opacity", "rotation", "font_size"]},
    "add_header_footer": {"mutating": True, "params": ["pages", "header", "footer", "font_size"]},
    "add_annotation": {"mutating": True, "params": ["pages", "annotation", "target_text", "bbox", "note"]},
    "rotate_pages": {"mutating": True, "params": ["pages", "angle"]},
    "delete_pages": {"mutating": True, "params": ["pages"]},
    "reorder_pages": {"mutating": True, "params": ["order"]},
    "extract_pages": {"mutating": False, "params": ["pages", "output"]},
    "split_document": {"mutating": False, "params": ["parts", "every"]},
    "crop_pages": {"mutating": True, "params": ["pages", "margin", "box"]},
    "merge_documents": {"mutating": False, "params": ["files", "output"]},
    "update_metadata": {"mutating": True, "params": ["title", "author", "subject", "keywords"]},
    "fill_form": {"mutating": True, "params": ["fields"]},
    "compress": {"mutating": False, "params": ["level", "output"]},
    "add_searchable_text": {"mutating": False, "params": ["language", "output"]},
    "recalculate_totals": {"mutating": False, "params": ["calculation"]},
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
