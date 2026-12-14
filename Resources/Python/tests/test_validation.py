"""Structural and content validation tests."""

from __future__ import annotations

import pymupdf

from validate_pdf import validate_document


def _make(path, pages=1):
    doc = pymupdf.open()
    for index in range(pages):
        page = doc.new_page()
        page.insert_text((72, 72), "Quarterly Technical Report", fontsize=14)
    doc.save(str(path))
    doc.close()
    return path


def test_validation_passes_for_healthy_pdf(tmp_path):
    path = _make(tmp_path / "ok.pdf", pages=2)
    result = validate_document(str(path), {"page_count": 2})
    assert result["status"] == "passed"
    assert result["page_count"] == 2
    assert len(result["sha256"]) == 64
    assert all(check["status"] != "fail" for check in result["checks"])


def test_validation_fails_on_page_count_mismatch(tmp_path):
    path = _make(tmp_path / "mismatch.pdf", pages=1)
    result = validate_document(str(path), {"page_count": 3})
    assert result["status"] == "failed"
    failed = [check for check in result["checks"] if check["status"] == "fail"]
    assert any(check["id"] == "page_count" for check in failed)


def test_validation_detects_text_that_still_exists(tmp_path):
    path = _make(tmp_path / "present.pdf")
    result = validate_document(str(path), {
        "absent_text": [{"text": "Quarterly Technical Report", "pages": [1]}],
    })
    assert result["status"] == "failed"


def test_validation_missing_file():
    result = validate_document("/private/tmp/aaira-does-not-exist.pdf")
    assert result["status"] == "failed"
    assert result["checks"][0]["id"] == "exists"


def test_absent_text_is_not_assumed_on_blank_scanned_page(tmp_path):
    """An image page where OCR finds nothing must warn, never silently pass."""
    source = pymupdf.open()
    source.new_page(width=300, height=200)
    png = tmp_path / "blank.png"
    source[0].get_pixmap(dpi=72).save(str(png))
    source.close()

    scanned = pymupdf.open()
    target = scanned.new_page(width=300, height=200)
    target.insert_image(target.rect, filename=str(png))
    path = tmp_path / "blank-scan.pdf"
    scanned.save(str(path))
    scanned.close()

    result = validate_document(str(path), {
        "absent_text": [{"text": "UNSIGNED CORRECTED DRAFT", "pages": [1]}],
    })
    check = next(c for c in result["checks"] if c["id"].startswith("absent"))
    assert check["status"] in ("warn",) or result["status"] == "failed"
