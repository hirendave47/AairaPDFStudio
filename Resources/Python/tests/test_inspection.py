"""Document inspection and classification tests."""

from __future__ import annotations

import pytest

from common import EngineError
from inspect_pdf import inspect_document, text_pages


def test_native_text_document(text_pdf):
    info = inspect_document(str(text_pdf))
    assert info["page_count"] == 3
    assert info["document_classification"] == "text"
    assert info["has_text_layer"] is True
    assert info["encrypted"] is False
    assert len(info["sha256"]) == 64
    assert all(page["classification"] == "text" for page in info["pages"])
    assert all(page["orientation"] == "portrait" for page in info["pages"])
    assert all(page["width"] == 595 and page["height"] == 842 for page in info["pages"])
    assert "images" in info["pages"][0]
    assert "annotations" in info["pages"][0]
    assert "links" in info["pages"][0]
    assert "Quarterly Technical Report" in info["page_texts"][1]


def test_scanned_document_is_classified(scanned_pdf):
    info = inspect_document(str(scanned_pdf))
    assert info["document_classification"] == "scanned"
    assert info["has_text_layer"] is False
    assert info["pages"][0]["image_count"] >= 1
    assert info["pages"][0]["classification"] == "scanned"


def test_blank_page_is_empty(blank_pdf):
    info = inspect_document(str(blank_pdf))
    assert info["document_classification"] == "text"
    assert info["pages"][0]["classification"] == "empty"
    assert info["page_texts"][1].strip() == ""


def test_text_pages_respects_selection(text_pdf):
    result = text_pages(str(text_pdf), [2])
    assert len(result["pages"]) == 1
    page = result["pages"][0]
    assert page["page"] == 2
    assert "Section 2" in page["text"]
    assert page["blocks"]


def test_inspection_reports_missing_and_corrupted_file(tmp_path):
    with pytest.raises(EngineError) as error:
        inspect_document(str(tmp_path / "nope.pdf"))
    assert error.value.code == "file_not_found"

    corrupt = tmp_path / "corrupt.pdf"
    corrupt.write_bytes(b"not a real pdf document")
    with pytest.raises(EngineError) as corrupt_err:
        inspect_document(str(corrupt))
    assert corrupt_err.value.code == "corrupted_pdf"
