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
