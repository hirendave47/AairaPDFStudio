"""Visual comparison and rendering tests."""

from __future__ import annotations

import pymupdf

from compare_pdf import compare_documents, render_pages


def test_identical_documents_report_no_changes(text_pdf, tmp_path):
    copy = tmp_path / "copy.pdf"
    copy.write_bytes(text_pdf.read_bytes())
    result = compare_documents(str(text_pdf), str(copy), dpi=60)
    assert result["changed_pages"] == []
    assert result["summary"]["changed_page_count"] == 0


def test_redacted_page_is_detected(text_pdf, tmp_path):
    modified = tmp_path / "modified.pdf"
    doc = pymupdf.open(str(text_pdf))
    page = doc[0]
    hits = page.search_for("UNSIGNED CORRECTED DRAFT")
    assert hits, "fixture must contain the stamp"
    page.add_redact_annot(hits[0], fill=(1, 1, 1))
    page.apply_redactions()
    doc.save(str(modified))
    doc.close()

    result = compare_documents(str(text_pdf), str(modified), dpi=60,
                               preview_dir=str(tmp_path / "previews"))
    assert result["changed_pages"] == [1]
    assert result["pages"][0]["regions"]
    assert result["pages"][0]["difference_percent"] > 0


def test_render_pages_writes_pngs(text_pdf, tmp_path):
    result = render_pages(str(text_pdf), [2], dpi=72, output_dir=str(tmp_path / "render"))
    assert len(result["pages"]) == 1
    page = result["pages"][0]
    assert page["page"] == 2
    assert page["width"] > 0 and page["height"] > 0
    assert (tmp_path / "render" / "page-002.png").is_file()


def test_page_count_change_is_reported(text_pdf, tmp_path):
    modified = tmp_path / "short.pdf"
    doc = pymupdf.open(str(text_pdf))
    doc.delete_page(2)
    doc.save(str(modified))
    doc.close()
    result = compare_documents(str(text_pdf), str(modified), dpi=60)
    assert result["page_count_original"] == 3
    assert result["page_count_modified"] == 2
    assert 3 in result["changed_pages"]
