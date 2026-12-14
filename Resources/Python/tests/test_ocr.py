"""OCR tests. Skipped automatically when Tesseract is not installed."""

from __future__ import annotations

import pymupdf
import pytest

from ocr_engine import ocr_available, ocr_page_text

pytestmark = pytest.mark.skipif(not ocr_available(), reason="Tesseract is not installed")

from ocr_engine import locate_text  # noqa: E402  (import after the skip marker)


def test_scanned_fixture_has_no_text_layer(scanned_pdf):
    doc = pymupdf.open(str(scanned_pdf))
    try:
        assert all(not page.get_text("text").strip() for page in doc)
    finally:
        doc.close()


def test_ocr_reads_scanned_page(scanned_pdf):
    result = ocr_page_text(1, str(scanned_pdf), dpi=150)
    assert "Quarterly" in result["text"]
    assert result["lines"]
    assert all(0.0 <= word["confidence"] <= 1.0
               for line in result["lines"] for word in line["words"])


def test_locate_text_falls_back_to_ocr(scanned_pdf):
    doc = pymupdf.open(str(scanned_pdf))
    try:
        found = locate_text(doc[0], "UNSIGNED CORRECTED DRAFT")
    finally:
        doc.close()
    assert found["source"] == "ocr"
    assert found["rects"]
    assert found["lines"]


def test_locate_text_reports_missing_target(scanned_pdf):
    doc = pymupdf.open(str(scanned_pdf))
    try:
        found = locate_text(doc[0], "THIS TEXT IS NOT ON THE PAGE")
    finally:
        doc.close()
    assert found["rects"] == []
    assert found["source"] == "none"


def test_locate_text_prefers_native_layer(text_pdf):
    doc = pymupdf.open(str(text_pdf))
    try:
        found = locate_text(doc[0], "UNSIGNED CORRECTED DRAFT")
    finally:
        doc.close()
    assert found["source"] == "native"
