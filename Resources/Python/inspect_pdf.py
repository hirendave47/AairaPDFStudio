"""Document inspection: structure, classification, fonts, images, security."""

from __future__ import annotations

import os
from pathlib import Path

import pymupdf

from common import (EngineError, MAX_PAGE_COUNT_DEFAULT, MAX_PDF_BYTES_DEFAULT,
                    find_tool, resolve_pages, run_tool, sha256_file, validate_pdf_size)
from layout_engine import detect_protected_regions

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


def _orientation(width: float, height: float) -> str:
    if abs(width - height) < 1.0:
        return "square"
    return "landscape" if width > height else "portrait"


def _image_metrics(page: pymupdf.Page, image_infos: list[dict]) -> tuple[float, float | None, list[dict]]:
    page_area = abs(page.rect.width * page.rect.height) or 1.0
    total = 0.0
    largest_pixels = 0
    largest_dpi: float | None = None
    images_out: list[dict] = []

    for info in image_infos:
        bbox = info.get("bbox")
        width_px = int(info.get("width") or 0)
        height_px = int(info.get("height") or 0)
        dpi_x: float | None = None
        if bbox and len(bbox) == 4:
            box_w = abs(bbox[2] - bbox[0])
            box_h = abs(bbox[3] - bbox[1])
            total += box_w * box_h
            if box_w > 0 and width_px > 0:
                dpi_x = round(width_px / (box_w / 72.0), 1)
        elif page.rect.width > 0 and width_px > 0:
            dpi_x = round(width_px / (page.rect.width / 72.0), 1)

        pixels = width_px * height_px
        if pixels > largest_pixels and dpi_x is not None:
            largest_pixels = pixels
            largest_dpi = dpi_x

        if len(images_out) < 50:
            images_out.append({
                "width": width_px,
                "height": height_px,
                "bpc": info.get("bpc"),
                "colorspace": str(info.get("cs-name") or info.get("colorspace") or ""),
                "estimated_dpi": dpi_x,
                "bbox": [round(float(v), 2) for v in bbox] if bbox and len(bbox) == 4 else None,
            })

    return min(1.0, total / page_area), largest_dpi, images_out


def _signature_info(doc: pymupdf.Document, path: str) -> dict:
    """Detect digital signature fields without trusting embedded visuals."""
    result = {
        "has_signature_fields": False,
        "field_names": [],
        "signed": False,
        "detail": None,
        "signature_flags": None,
    }
    try:
        fields = doc.get_sigflags()  # -1 => none, 1..3 => signature flags
        result["signature_flags"] = fields
        result["has_signature_fields"] = fields is not None and fields > 0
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
        try:
            proc = run_tool([tool, path], timeout=30)
            text = (proc["stdout"] + proc["stderr"]).strip()
            result["detail"] = text[:2000] if text else None
            if "Signature #" in text and ("Signature Validation" in text or "Signer Certificate" in text):
                result["signed"] = True
                result["has_signature_fields"] = True
        except EngineError as exc:
            result["detail"] = f"pdfsig skipped: {exc.message}"
    return result


def _permissions(doc: pymupdf.Document, path: str) -> dict:
    perms = doc.permissions
    is_encrypted = bool(getattr(doc, "is_encrypted", False) or doc.needs_pass)
    if perms is None:
        info = {
            "encrypted": is_encrypted,
            "restricted": is_encrypted,
            "can_print": not is_encrypted,
            "can_copy": not is_encrypted,
            "can_annotate": not is_encrypted,
            "can_modify": not is_encrypted,
        }
    else:
        raw = int(perms)
        can_modify = bool(raw & pymupdf.PDF_PERM_MODIFY)
        info = {
            "encrypted": is_encrypted,
            "restricted": is_encrypted and (raw != -1 or not can_modify),
            "raw": raw,
            "can_print": bool(raw & pymupdf.PDF_PERM_PRINT),
            "can_copy": bool(raw & pymupdf.PDF_PERM_COPY),
            "can_annotate": bool(raw & pymupdf.PDF_PERM_ANNOTATE),
            "can_modify": can_modify if is_encrypted else True,
        }
    try:
        import pikepdf

        with pikepdf.open(path) as pdf:
            info["pikepdf_encrypted"] = bool(pdf.is_encrypted)
            info["linearized"] = bool(pdf.is_linearized)
            if pdf.is_encrypted:
                allow = pdf.allow
                info["can_print"] = bool(allow.print_lowres or allow.print_highres)
                info["can_copy"] = bool(allow.extract)
                info["can_annotate"] = bool(allow.modify_annotation)
                info["can_modify"] = bool(allow.modify_other or allow.modify_assembly or allow.modify_form)
                info["restricted"] = not info["can_modify"]
    except Exception:
        pass
    return info


def _secondary_verification(path: str) -> dict:
    """Run non-blocking secondary verification using Poppler and QPDF (AGENTS.md §8)."""
    summary: dict = {}
    pdfinfo = find_tool("pdfinfo")
    if pdfinfo:
        try:
            proc = run_tool([pdfinfo, path], timeout=20)
            if proc["exit_code"] == 0:
                parsed = {}
                for line in proc["stdout"].splitlines():
                    if ":" in line:
                        key, _, value = line.partition(":")
                        parsed[key.strip().lower()] = value.strip()
                summary["pdfinfo_pages"] = int(parsed["pages"]) if parsed.get("pages", "").isdigit() else None
                summary["pdfinfo_version"] = parsed.get("pdf version")
                summary["pdfinfo_encrypted"] = parsed.get("encrypted")
            else:
                summary["pdfinfo_warning"] = (proc["stderr"] or proc["stdout"]).strip()[:300]
        except EngineError as exc:
            summary["pdfinfo_warning"] = exc.message

    qpdf = find_tool("qpdf")
    if qpdf:
        try:
            proc = run_tool([qpdf, "--check", path], timeout=30)
            if proc["exit_code"] == 0:
                summary["qpdf_status"] = "ok"
            else:
                detail = (proc["stdout"] + proc["stderr"]).strip()[-400:]
                summary["qpdf_status"] = "warning" if "succeeded with warnings" in detail.lower() else "error"
                summary["qpdf_detail"] = detail
        except EngineError as exc:
            summary["qpdf_status"] = "skipped"
            summary["qpdf_detail"] = exc.message

    pdffonts = find_tool("pdffonts")
    if pdffonts:
        try:
            proc = run_tool([pdffonts, path], timeout=20)
            if proc["exit_code"] == 0:
                data_lines = [ln for ln in proc["stdout"].splitlines()[2:] if ln.strip()]
                summary["pdffonts_count"] = len(data_lines)
        except EngineError:
            pass

    return summary


def inspect_document(path: str | Path, include_text: bool = True, max_text_chars: int = 200000,
                     max_pages_text: int = 40,
                     max_pdf_bytes: int = MAX_PDF_BYTES_DEFAULT,
                     max_page_count: int = MAX_PAGE_COUNT_DEFAULT,
                     run_secondary: bool = True) -> dict:
    """Inspect a PDF and return a JSON-serialisable structure description."""
    path_str = str(path)
    if not os.path.isfile(path_str):
        raise EngineError(f"PDF not found: {path_str}", "file_not_found")
    file_size = validate_pdf_size(Path(path_str), max_pdf_bytes)

    try:
        doc = pymupdf.open(path_str)
    except Exception as exc:
        raise EngineError(f"Could not read PDF (file may be corrupted or damaged): {exc}",
                          "corrupted_pdf") from exc

    try:
        if doc.needs_pass:
            raise EngineError("This PDF is password protected and cannot be read",
                              "encrypted_document")
        if max_page_count > 0 and doc.page_count > max_page_count:
            raise EngineError(
                f"Document has {doc.page_count} pages, exceeding the {max_page_count}-page limit.",
                "too_many_pages",
                {"page_count": doc.page_count, "max_page_count": max_page_count},
            )

        pages = []
        total_text = 0
        page_texts: dict[int, str] = {}
        for index in range(doc.page_count):
            try:
                page = doc[index]
                text = page.get_text("text")
                stripped_len = len(text.strip())
                total_text += stripped_len
                if include_text and index < max_pages_text:
                    page_texts[index + 1] = text
                rect = page.rect
                image_infos = page.get_image_info()
                img_ratio, est_dpi, image_details = _image_metrics(page, image_infos)
                has_vector = len(page.get_drawings()) > 0
                raw_annots = list(page.annots() or [])
                annot_details = [
                    {
                        "type": (a.type[1] if isinstance(a.type, tuple) and len(a.type) > 1 else str(a.type)),
                        "content": ((a.info or {}).get("content") or "")[:200],
                        "rect": [round(float(v), 2) for v in a.rect],
                    }
                    for a in raw_annots[:50]
                ]
                raw_links = list(page.get_links() or [])
                link_details = [
                    {
                        "uri": link.get("uri"),
                        "target_page": (int(link["page"]) + 1) if isinstance(link.get("page"), int) else None,
                        "rect": [round(float(v), 2) for v in link["from"]] if link.get("from") else None,
                    }
                    for link in raw_links[:100]
                ]
                width_r = round(rect.width, 2)
                height_r = round(rect.height, 2)
                pages.append({
                    "number": index + 1,
                    "width": width_r,
                    "height": height_r,
                    "orientation": _orientation(width_r, height_r),
                    "rotation": page.rotation,
                    "media_box": [round(v, 2) for v in page.mediabox],
                    "crop_box": [round(v, 2) for v in page.cropbox],
                    "has_text": stripped_len > 0,
                    "text_length": stripped_len,
                    "image_count": len(image_infos),
                    "image_area_ratio": round(img_ratio, 3),
                    "estimated_image_dpi": est_dpi,
                    "images": image_details,
                    "has_vector_drawings": has_vector,
                    "annotation_count": len(raw_annots),
                    "annotations": annot_details,
                    "link_count": len(raw_links),
                    "links": link_details,
                    "classification": _page_classification(stripped_len, img_ratio, has_vector),
                })
            except Exception as exc:
                pages.append({
                    "number": index + 1,
                    "width": 0.0,
                    "height": 0.0,
                    "orientation": "unknown",
                    "rotation": 0,
                    "media_box": [0.0, 0.0, 0.0, 0.0],
                    "crop_box": [0.0, 0.0, 0.0, 0.0],
                    "has_text": False,
                    "text_length": 0,
                    "image_count": 0,
                    "image_area_ratio": 0.0,
                    "estimated_image_dpi": None,
                    "images": [],
                    "has_vector_drawings": False,
                    "annotation_count": 0,
                    "annotations": [],
                    "link_count": 0,
                    "links": [],
                    "classification": "damaged",
                    "error": str(exc)[:200],
                })

        fonts = []
        seen_fonts = set()
        for index in range(min(doc.page_count, 50)):
            if pages[index]["classification"] == "damaged":
                continue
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
            for page in doc:
                for widget in page.widgets() or []:
                    raw_value = widget.field_value
                    if not isinstance(raw_value, (str, int, float, bool)):
                        raw_value = str(raw_value) if raw_value is not None else None
                    form_fields.append({
                        "name": widget.field_name,
                        "type": str(widget.field_type_string),
                        "page": page.number + 1,
                        "value": raw_value,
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
        if "damaged" in classes and len(classes) == 1:
            overall = "damaged"
        elif classes <= {"scanned"}:
            overall = "scanned"
        elif classes <= {"text", "empty", "vector"}:
            overall = "text"
        elif "scanned" in classes or "hybrid" in classes:
            overall = "hybrid"
        else:
            overall = "mixed"

        metadata = {k: v for k, v in (doc.metadata or {}).items() if v}
        permissions = _permissions(doc, path_str)
        signatures = _signature_info(doc, path_str)
        protected_regions: list[dict] = []
        visual_marks: list[dict] = []
        for idx in range(doc.page_count):
            if pages[idx]["classification"] == "damaged":
                continue
            for region in detect_protected_regions(doc[idx], idx + 1):
                entry = region.to_dict()
                protected_regions.append(entry)
                if region.kind != "cryptographic_signature":
                    visual_marks.append(entry)
        signatures["visual_marks"] = visual_marks
        pdf_version = doc.metadata.get("format") if doc.metadata else None
        page_count = doc.page_count
        encrypted = bool(doc.needs_pass or permissions.get("encrypted"))
    finally:
        doc.close()

    result = {
        "path": path_str,
        "file_size": file_size,
        "sha256": sha256_file(path_str),
        "pdf_version": pdf_version,
        "page_count": page_count,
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
        "permissions": permissions,
        "signatures": signatures,
        "protected_regions": protected_regions,
        "encrypted": encrypted,
    }
    if run_secondary:
        result["secondary_verification"] = _secondary_verification(path_str)

    if include_text:
        if total_text <= max_text_chars:
            result["page_texts"] = page_texts
        else:
            per_page_cap = max(200, max_text_chars // max(1, len(page_texts)))
            result["page_texts"] = {page: text[:per_page_cap] for page, text in page_texts.items()}
            result["text_truncated"] = True
    return result


def text_pages(path: str | Path, pages_spec=None, max_chars_per_page: int = 20000) -> dict:
    doc = pymupdf.open(str(path))
    try:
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
        return {"pages": out}
    finally:
        doc.close()
