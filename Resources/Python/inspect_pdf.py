"""Document inspection: structure, classification, fonts, images, security."""

from __future__ import annotations

import os

import pymupdf

from common import EngineError, find_tool, resolve_pages, run_tool, sha256_file

MIN_TEXT_CHARS = 25


def _page_classification(text_len: int, image_area_ratio: float, has_vector: bool) -> str:
    if text_len >= MIN_TEXT_CHARS and image_area_ratio >= 0.45:
        return "hybrid"
    if text_len >= MIN_TEXT_CHARS:
        return "text"
    if image_area_ratio > 0.05:
        return "scanned"
    if has_vector:
        return "vector"
    return "empty"


def _image_area_ratio(page: pymupdf.Page) -> float:
    page_area = abs(page.rect.width * page.rect.height) or 1.0
    total = 0.0
    for info in page.get_image_info():
        bbox = info.get("bbox")
        if not bbox:
            continue
        total += abs((bbox[2] - bbox[0]) * (bbox[3] - bbox[1]))
    return min(1.0, total / page_area)


def _estimate_dpi(page: pymupdf.Page) -> float | None:
    infos = page.get_image_info()
    if not infos or page.rect.width <= 0:
        return None
    info = max(infos, key=lambda i: i.get("width", 0) * i.get("height", 0))
    pixels = info.get("width", 0)
    if not pixels:
        return None
    return round(pixels / (page.rect.width / 72.0), 1)


def _signature_info(doc: pymupdf.Document) -> dict:
    """Detect digital signature fields without trusting embedded visuals."""
    result = {"has_signature_fields": False, "field_names": [], "signed": False, "detail": None}
    try:
        fields = doc.get_sigflags()  # -1 => none, 1..3 => signature flags
        result["signature_flags"] = fields
        result["has_signature_fields"] = fields is not None and fields >= 0
    except Exception:
        result["signature_flags"] = None
    try:
        widget_names = []
        for page in doc:
            for widget in page.widgets() or []:
                if getattr(widget, "field_type", None) == pymupdf.PDF_WIDGET_TYPE_SIGNATURE:
                    widget_names.append(widget.field_name or "Signature")
        result["field_names"] = widget_names
        if widget_names:
            result["has_signature_fields"] = True
    except Exception:
        pass
    tool = find_tool("pdfsig")
    if tool:
        proc = run_tool([tool, doc.name], timeout=30)
        text = proc["stdout"] + proc["stderr"]
        result["detail"] = text.strip()[:2000]
        if "Signature #" in text and "Signature Validation" in text:
            result["signed"] = True
    return result


def _permissions(doc: pymupdf.Document) -> dict:
    perms = doc.permissions
    if perms is None:
        return {"encrypted": bool(doc.needs_pass), "restricted": False}
    return {
        "encrypted": bool(doc.needs_pass),
        "restricted": int(perms) != -1,
        "raw": int(perms),
        "can_print": bool(perms & pymupdf.PDF_PERM_PRINT),
        "can_copy": bool(perms & pymupdf.PDF_PERM_COPY),
        "can_annotate": bool(perms & pymupdf.PDF_PERM_ANNOTATE),
        "can_modify": bool(perms & pymupdf.PDF_PERM_MODIFY),
    }


def inspect_document(path: str, include_text: bool = True, max_text_chars: int = 200000,
                     max_pages_text: int = 40) -> dict:
    """Inspect a PDF and return a JSON-serialisable structure description."""
    if not os.path.isfile(path):
        raise EngineError(f"PDF not found: {path}", "file_not_found")
    doc = pymupdf.open(path)
    if doc.needs_pass:
        raise EngineError("This PDF is password protected and cannot be read",
                          "encrypted_document")

    pages = []
    total_text = 0
    page_texts: dict[int, str] = {}
    for index in range(doc.page_count):
        page = doc[index]
        text = page.get_text("text") if include_text else ""
        total_text += len(text.strip())
        if include_text and index < max_pages_text:
            page_texts[index + 1] = text
        rect = page.rect
        image_infos = page.get_image_info()
        pages.append({
            "number": index + 1,
            "width": round(rect.width, 2),
            "height": round(rect.height, 2),
            "rotation": page.rotation,
            "media_box": [round(v, 2) for v in page.mediabox],
            "crop_box": [round(v, 2) for v in page.cropbox],
            "has_text": bool(text.strip()),
            "text_length": len(text.strip()),
            "image_count": len(image_infos),
            "image_area_ratio": round(_image_area_ratio(page), 3),
            "estimated_image_dpi": _estimate_dpi(page),
            "has_vector_drawings": len(page.get_drawings()) > 0,
            "annotation_count": len(list(page.annots() or [])),
            "link_count": len(page.get_links()),
            "classification": _page_classification(
                len(text.strip()), _image_area_ratio(page), len(page.get_drawings()) > 0
            ),
        })

    fonts = []
    seen_fonts = set()
    for index in range(min(doc.page_count, 50)):
        for font in doc[index].get_fonts(full=True):
            xref, ext, ftype, basefont, name, encoding = font[:6]
            key = (xref, basefont)
            if key in seen_fonts:
                continue
            seen_fonts.add(key)
            fonts.append({
                "page": index + 1,
                "reference": xref,
                "extension": ext,
                "type": ftype,
                "base_font": basefont,
                "encoding": encoding,
                "embedded": xref != 0,
            })

    form_fields = []
    try:
        for index, widget in enumerate(doc.widgets() or []):
            form_fields.append({
                "name": widget.field_name,
                "type": str(widget.field_type_string),
                "page": widget.page.number + 1 if hasattr(widget, "page") and widget.page else None,
                "value": widget.field_value if isinstance(widget.field_value, (str, int, float, bool)) else None,
                "read_only": bool(widget.field_flags & pymupdf.PDF_FIELD_IS_READ_ONLY)
                if getattr(widget, "field_flags", None) is not None else False,
            })
    except Exception:
        pass

    toc = []
    try:
        toc = [{"level": item[0], "title": item[1], "page": item[2]} for item in doc.get_toc()]
    except Exception:
        pass

    classes = {page["classification"] for page in pages}
    if classes <= {"scanned"}:
        overall = "scanned"
    elif classes <= {"text", "empty", "vector"}:
        overall = "text"
    elif "scanned" in classes:
        overall = "hybrid"
    else:
        overall = "mixed"

    metadata = {k: v for k, v in (doc.metadata or {}).items() if v}

    result = {
        "path": str(path),
        "file_size": os.path.getsize(path),
        "sha256": sha256_file(path),
        "pdf_version": doc.metadata.get("format") if doc.metadata else None,
        "page_count": doc.page_count,
        "page_size_mixed": len({(p["width"], p["height"]) for p in pages}) > 1,
        "document_classification": overall,
        "has_text_layer": any(p["text_length"] > 0 for p in pages),
        "has_images": any(p["image_count"] > 0 for p in pages),
        "total_text_length": total_text,
        "pages": pages,
        "fonts": fonts,
        "form_fields": form_fields,
        "bookmarks": toc,
        "metadata": metadata,
        "permissions": _permissions(doc),
        "signatures": _signature_info(doc),
        "encrypted": bool(doc.needs_pass),
    }

    if include_text:
        if total_text <= max_text_chars:
            result["page_texts"] = page_texts
        else:
            result["page_texts"] = {
                page: text[:max_text_chars // max(1, len(page_texts))]
                for page, text in page_texts.items()
            }
            result["text_truncated"] = True
    doc.close()
    return result


def text_pages(path: str, pages_spec=None, max_chars_per_page: int = 20000) -> dict:
    doc = pymupdf.open(path)
    selection = resolve_pages(pages_spec, doc.page_count)
    out = []
    for number in selection:
        page = doc[number - 1]
        text = page.get_text("text")
        blocks = []
        for block in page.get_text("blocks"):
            x0, y0, x1, y1, content, block_no, block_type = block
            if block_type != 0:
                continue
            blocks.append({
                "bbox": [round(v, 2) for v in (x0, y0, x1, y1)],
                "text": content[:4000],
            })
        out.append({
            "page": number,
            "text": text[:max_chars_per_page],
            "blocks": blocks,
            "has_text": bool(text.strip()),
        })
    doc.close()
    return {"pages": out}
