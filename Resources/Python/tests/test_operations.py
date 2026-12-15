"""End-to-end operation tests through the JSON entry point (`main._execute`)."""

from __future__ import annotations

import pymupdf
import pytest

import main
from common import EngineError, sha256_file


def run_operations(tmp_path, source, operations, name="out.pdf", **args):
    output = tmp_path / name
    request = {
        "pdf": str(source),
        "output": str(output),
        "args": {"operations": operations, "job_dir": str(tmp_path / "job"), **args},
    }
    return main._execute(request), output


def page_texts(path):
    doc = pymupdf.open(str(path))
    try:
        return [page.get_text("text") for page in doc]
    finally:
        doc.close()


def test_remove_text_from_native_pdf(text_pdf, tmp_path):
    original_hash = sha256_file(text_pdf)
    result, output = run_operations(tmp_path, text_pdf, [{
        "type": "remove_text", "target_text": "UNSIGNED CORRECTED DRAFT", "pages": "all",
    }])
    assert output.is_file()
    assert result["verification"]["status"] == "passed"
    assert result["page_count"] == 3
    assert result["operations"][0]["details"]["occurrences"] == 3
    assert all("UNSIGNED CORRECTED DRAFT" not in text for text in page_texts(output))
    assert all("Quarterly Technical Report" in text for text in page_texts(output))
    assert sha256_file(text_pdf) == original_hash, "the source document must be untouched"
    assert result["output_sha256"] != original_hash


def test_remove_text_from_scanned_pdf_uses_pixel_redaction(scanned_pdf, tmp_path):
    result, output = run_operations(tmp_path, scanned_pdf, [{
        "type": "remove_text", "target_text": "UNSIGNED CORRECTED DRAFT",
    }])
    details = result["operations"][0]["details"]
    assert details["occurrences"] == 1
    assert details["pages"][0]["pixel_redaction"] is True
    assert result["verification"]["status"] == "passed"


def test_add_page_numbers(text_pdf, tmp_path):
    result, output = run_operations(tmp_path, text_pdf, [{
        "type": "add_page_numbers", "pages": "all", "position": "bottom_center",
        "format": "Page {page} of {total}",
    }])
    assert result["verification"]["status"] == "passed"
    doc = pymupdf.open(str(output))
    try:
        for number, page in enumerate(doc, start=1):
            assert page.search_for(f"Page {number} of 3")
    finally:
        doc.close()


def test_rotate_pages_records_expected_rotation(text_pdf, tmp_path):
    result, output = run_operations(tmp_path, text_pdf, [{
        "type": "rotate_pages", "pages": [1], "angle": 90,
    }])
    assert result["verification"]["status"] == "passed"
    doc = pymupdf.open(str(output))
    try:
        assert doc[0].rotation == 90
        assert doc[1].rotation == 0
    finally:
        doc.close()


def test_delete_pages_updates_page_count(text_pdf, tmp_path):
    result, output = run_operations(tmp_path, text_pdf, [{
        "type": "delete_pages", "page": 2,
    }])
    assert result["page_count"] == 2
    assert result["verification"]["status"] == "passed"
    assert len(page_texts(output)) == 2


def test_extract_pages_writes_side_output(text_pdf, tmp_path):
    result, _ = run_operations(tmp_path, text_pdf, [{
        "type": "extract_pages", "pages": [2],
    }])
    assert result["side_outputs"]
    extracted = pymupdf.open(result["side_outputs"][0])
    try:
        assert extracted.page_count == 1
        assert "Section 2" in extracted[0].get_text("text")
    finally:
        extracted.close()


def test_update_metadata(text_pdf, tmp_path):
    _, output = run_operations(tmp_path, text_pdf, [{
        "type": "update_metadata", "title": "Annual Technical Report", "author": "Aaira",
    }])
    doc = pymupdf.open(str(output))
    try:
        assert doc.metadata["title"] == "Annual Technical Report"
        assert doc.metadata["author"] == "Aaira"
    finally:
        doc.close()


def test_crop_pages_shrinks_crop_box(text_pdf, tmp_path):
    _, output = run_operations(tmp_path, text_pdf, [{
        "type": "crop_pages", "pages": [1], "margin": 24,
    }])
    doc = pymupdf.open(str(output))
    try:
        assert doc[0].cropbox.width < doc[0].mediabox.width
    finally:
        doc.close()


def test_watermark_is_searchable(text_pdf, tmp_path):
    result, output = run_operations(tmp_path, text_pdf, [{
        "type": "add_watermark", "text": "CONFIDENTIAL", "opacity": 0.2,
    }])
    assert result["verification"]["status"] == "passed"
    assert all("CONFIDENTIAL" in text for text in page_texts(output))


def test_refuses_to_overwrite_source(text_pdf):
    with pytest.raises(EngineError) as error:
        main._execute({
            "pdf": str(text_pdf),
            "output": str(text_pdf),
            "args": {"operations": [{"type": "add_page_numbers"}]},
        })
    assert error.value.code == "invalid_output"


def test_rejects_unknown_operation(text_pdf, tmp_path):
    with pytest.raises(EngineError) as error:
        run_operations(tmp_path, text_pdf, [{"type": "run_shell_command"}])
    assert error.value.code == "unknown_operation"


def test_rejects_out_of_range_page(text_pdf, tmp_path):
    with pytest.raises(EngineError) as error:
        run_operations(tmp_path, text_pdf, [{"type": "delete_pages", "page": 99}])
    assert error.value.code == "invalid_page"


def test_redact_region_removes_text_in_bbox(text_pdf, tmp_path):
    result, output = run_operations(tmp_path, text_pdf, [{
        "type": "redact_region", "pages": [1], "bbox": [60, 720, 320, 755],
    }])
    assert result["operations"][0]["status"] == "ok"
    assert "UNSIGNED CORRECTED DRAFT" not in page_texts(output)[0]
    assert "UNSIGNED CORRECTED DRAFT" in page_texts(output)[1]


def test_convert_amount_to_words_operation(text_pdf, tmp_path):
    result, _ = run_operations(tmp_path, text_pdf, [{
        "type": "convert_amount_to_words", "amount": "49694.92", "currency": "INR",
    }])
    details = result["operations"][0]["details"]
    assert details["formatted"] == "49,694.92"
    assert details["words"].startswith("Forty-nine thousand")


def test_extract_text_writes_json_side_output(text_pdf, tmp_path):
    import json
    from pathlib import Path

    result, _ = run_operations(tmp_path, text_pdf, [{
        "type": "extract_text", "pages": [1, 2],
    }])
    assert result["side_outputs"]
    payload = json.loads(Path(result["side_outputs"][0]).read_text(encoding="utf-8"))
    assert len(payload["pages"]) == 2
    assert "Quarterly Technical Report" in payload["pages"][0]["text"]


def test_generate_corrected_draft_creates_unsigned_pdf(text_pdf, tmp_path):
    result, _ = run_operations(tmp_path, text_pdf, [{
        "type": "generate_corrected_draft",
        "title": "Invoice Revision",
        "items": [{"description": "Service", "quantity": 2, "unit_price": "500.00", "tax_rate": 18}],
        "currency": "INR",
    }])
    assert result["side_outputs"]
    draft = pymupdf.open(result["side_outputs"][0])
    try:
        text = draft[0].get_text("text")
        assert "UNSIGNED CORRECTED REVISION DRAFT" in text
        assert "Invoice Revision" in text
    finally:
        draft.close()


def test_fill_form_remains_editable_by_default(tmp_path):
    form_pdf = tmp_path / "form.pdf"
    doc = pymupdf.open()
    page = doc.new_page(width=400, height=300)
    widget = pymupdf.Widget()
    widget.field_name = "customer_name"
    widget.field_type = pymupdf.PDF_WIDGET_TYPE_TEXT
    widget.rect = pymupdf.Rect(72, 72, 260, 96)
    page.add_widget(widget)
    doc.save(str(form_pdf))
    doc.close()

    result, output = run_operations(tmp_path, form_pdf, [{
        "type": "fill_form", "fields": {"customer_name": "Acme Corp"},
    }])
    assert result["operations"][0]["details"]["flattened"] is False
    out_doc = pymupdf.open(str(output))
    try:
        widgets = list(out_doc[0].widgets() or [])
        assert len(widgets) == 1
        assert widgets[0].field_value == "Acme Corp"
    finally:
        out_doc.close()


def test_compress_lossless_marks_non_lossy(text_pdf, tmp_path):
    result, output = run_operations(tmp_path, text_pdf, [{
        "type": "compress", "level": "lossless",
    }])
    assert output.is_file()
    details = result["operations"][0]["details"]
    assert details["level"] == "lossless"
    assert details["lossy"] is False


def test_merge_documents_blocked_without_allow_user_paths(text_pdf, blank_pdf, tmp_path):
    with pytest.raises(EngineError) as error:
        run_operations(tmp_path, text_pdf, [{
            "type": "merge_documents", "files": [str(blank_pdf)],
        }])
    assert error.value.code == "invalid_path"


def test_replace_text_bbox_ocr_garbled_and_sidecar_refresh(tmp_path):
    import pymupdf
    from operations import execute_operation

    pdf_path = tmp_path / "scanned.pdf"
    doc = pymupdf.open()
    page = doc.new_page(width=595, height=842)
    # Draw a white-ish image so the page has no native text and behaves like a scanned page.
    pix = pymupdf.Pixmap(pymupdf.csRGB, pymupdf.IRect(0, 0, 595, 842), False)
    pix.clear_with(255)
    page.insert_image(page.rect, pixmap=pix)
    doc.save(pdf_path)
    doc.close()

    sidecar = {
        1: [
            {
                "text": "945,76",
                "rect": [300.0, 200.0, 340.0, 212.0],
                "confidence": 0.9,
                "words": [{"text": "945,76", "rect": [300.0, 200.0, 340.0, 212.0], "confidence": 0.9}],
            },
            {
                "text": "13,135.59",
                "rect": [300.0, 240.0, 355.0, 252.0],
                "confidence": 0.95,
                "words": [{"text": "13,135.59", "rect": [300.0, 240.0, 355.0, 252.0], "confidence": 0.95}],
            },
            {
                "text": "13,135.59",
                "rect": [300.0, 270.0, 355.0, 282.0],
                "confidence": 0.95,
                "words": [{"text": "13,135.59", "rect": [300.0, 270.0, 355.0, 282.0], "confidence": 0.95}],
            },
        ]
    }
    doc = pymupdf.open(pdf_path)
    ctx = {"ocr_sidecar": sidecar, "ocr_language": "eng"}

    res1 = execute_operation(
        doc,
        {
            "id": "op-1",
            "type": "replace_text",
            "page": 1,
            "target_text": "945.76",
            "replacement_text": "1,125.76",
            "bbox": [300.0, 200.0, 340.0, 212.0],
            "align": 2,
        },
        ctx,
    )
    assert res1["status"] == "ok"
    assert res1["details"]["pages"][0]["replaced"] == 1

    # Sequential replace_text on the first 13,135.59 updates the in-memory sidecar so the next op hits only the second row.
    res2 = execute_operation(
        doc,
        {
            "id": "op-2",
            "type": "replace_text",
            "page": 1,
            "target_text": "13,135.59",
            "replacement_text": "15,135.59",
            "bbox": [300.0, 240.0, 355.0, 252.0],
            "align": 2,
        },
        ctx,
    )
    assert res2["status"] == "ok"
    res3 = execute_operation(
        doc,
        {
            "id": "op-3",
            "type": "replace_text",
            "page": 1,
            "target_text": "13,135.59",
            "replacement_text": "16,143.89",
            "align": 2,
        },
        ctx,
    )
    assert res3["status"] == "ok"
    assert res3["details"]["pages"][0]["replaced"] == 1
    page_text = doc[0].get_text("text")
    assert "1,125.76" in page_text
    assert "15,135.59" in page_text
    assert "16,143.89" in page_text
    doc.close()


def test_add_text_autofits_small_table_cell(tmp_path):
    import pymupdf
    from operations import execute_operation

    doc = pymupdf.open()
    doc.new_page(width=595, height=842)
    res = execute_operation(
        doc,
        {
            "id": "op-add",
            "type": "add_text",
            "page": 1,
            "text": "2,280.51",
            "bbox": [309.0, 302.0, 343.0, 313.0],
            "align": 2,
        },
        {},
    )
    assert res["status"] == "ok"
    assert res["details"]["overflows"] == 0
    assert "2,280.51" in doc[0].get_text("text")
    doc.close()


def test_adjacent_scanned_rows_not_erased_and_no_comma_wrap(tmp_path):
    import pymupdf
    from operations import execute_operation

    doc = pymupdf.open()
    page = doc.new_page(width=595, height=842)
    pix = pymupdf.Pixmap(pymupdf.csRGB, pymupdf.IRect(0, 0, 595, 842), False)
    pix.clear_with(255)
    page.insert_image(page.rect, pixmap=pix)

    sidecar = {
        1: [
            {
                "text": "46,694.92",
                "rect": [212.0, 291.0, 253.0, 301.0],
                "confidence": 0.95,
                "words": [{"text": "46,694.92", "rect": [212.0, 291.0, 253.0, 301.0], "confidence": 0.95}],
            },
            {
                "text": "20,338.98",
                "rect": [212.0, 301.0, 253.0, 311.0],
                "confidence": 0.95,
                "words": [{"text": "20,338.98", "rect": [212.0, 301.0, 253.0, 311.0], "confidence": 0.95}],
            },
            {
                "text": "1,830.51",
                "rect": [309.0, 302.0, 343.0, 313.0],
                "confidence": 0.95,
                "words": [{"text": "1,830.51", "rect": [309.0, 302.0, 343.0, 313.0], "confidence": 0.95}],
            },
        ]
    }
    ctx = {"ocr_sidecar": sidecar, "ocr_language": "eng"}
    r1 = execute_operation(doc, {"id": "op-1", "type": "replace_text", "page": 1, "target_text": "46,694.92", "replacement_text": "49,694.92", "align": 2}, ctx)
    r2 = execute_operation(doc, {"id": "op-2", "type": "replace_text", "page": 1, "target_text": "20,338.98", "replacement_text": "25,338.98", "align": 2}, ctx)
    r3 = execute_operation(doc, {"id": "op-3", "type": "replace_text", "page": 1, "target_text": "1,830.51", "replacement_text": "2,280.51", "bbox": [309, 302, 343, 313], "align": 2}, ctx)
    r4 = execute_operation(doc, {"id": "op-4", "type": "add_text", "page": 1, "text": "1,452.95", "bbox": [309, 364, 345, 373], "align": 2}, ctx)

    assert r1["status"] == "ok"
    assert r2["status"] == "ok"
    assert r3["status"] == "ok"
    assert r4["status"] == "ok"
    assert r4["details"]["overflows"] == 0
    text = doc[0].get_text("text")
    assert "49,694.92" in text
    assert "25,338.98" in text
    assert "2,280.51" in text
    assert "1,452.95" in text
    doc.close()
