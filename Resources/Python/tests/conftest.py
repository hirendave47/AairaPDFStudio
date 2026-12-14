"""Shared fixtures for the Aaira PDF Studio engine test-suite.

Every fixture builds a synthetic PDF in a temporary directory, so the tests
never depend on the user's documents and never mutate real files.
"""

from __future__ import annotations

import sys
from pathlib import Path

import pymupdf
import pytest

ENGINE_DIR = Path(__file__).resolve().parent.parent
if str(ENGINE_DIR) not in sys.path:
    sys.path.insert(0, str(ENGINE_DIR))


def build_text_pdf(path: Path, pages: int = 3) -> Path:
    doc = pymupdf.open()
    for index in range(pages):
        page = doc.new_page(width=595, height=842)
        page.insert_text((72, 90), "Quarterly Technical Report", fontsize=20)
        page.insert_text((72, 130), f"Section {index + 1}: revenue summary", fontsize=13)
        page.insert_text((72, 160), "Gross amount 49694.92   Tax 130915.25", fontsize=11)
        page.insert_text((72, 740), "UNSIGNED CORRECTED DRAFT", fontsize=12)
    doc.save(str(path))
    doc.close()
    return path


@pytest.fixture
def text_pdf(tmp_path: Path) -> Path:
    return build_text_pdf(tmp_path / "text.pdf")


@pytest.fixture
def scanned_pdf(tmp_path: Path) -> Path:
    """One-page image-only PDF that simulates a scanned document."""
    source = build_text_pdf(tmp_path / "scan-source.pdf", pages=1)
    src = pymupdf.open(str(source))
    out = pymupdf.open()
    png = tmp_path / "scan.png"
    for page in src:
        pix = page.get_pixmap(dpi=150)
        pix.save(str(png))
        target = out.new_page(width=page.rect.width, height=page.rect.height)
        target.insert_image(target.rect, filename=str(png))
    src.close()
    out.save(str(tmp_path / "scanned.pdf"))
    out.close()
    return tmp_path / "scanned.pdf"


@pytest.fixture
def invoice_pdf(tmp_path: Path) -> Path:
    """A small ruled table so pdfplumber can exercise table extraction."""
    path = tmp_path / "invoice.pdf"
    doc = pymupdf.open()
    page = doc.new_page(width=595, height=842)
    page.insert_text((72, 80), "TAX INVOICE", fontsize=18)
    rows = [
        ["Description", "Qty", "Rate", "Amount"],
        ["Widget", "2", "100.00", "200.00"],
        ["Gadget", "1", "49694.92", "49694.92"],
    ]
    x0, y0, row_height = 72, 120, 24
    widths = [240, 60, 100, 100]
    for row_index, row in enumerate(rows):
        top = y0 + row_index * row_height
        page.draw_rect(pymupdf.Rect(x0, top, x0 + sum(widths), top + row_height),
                       color=(0, 0, 0), width=0.7)
        x = x0
        for cell, width in zip(row, widths):
            page.insert_text((x + 4, top + 16), cell, fontsize=9)
            x += width
            page.draw_line(pymupdf.Point(x, top), pymupdf.Point(x, top + row_height),
                           color=(0, 0, 0), width=0.5)
    page.insert_text((72, 740), "UNSIGNED CORRECTED DRAFT", fontsize=12)
    doc.save(str(path))
    doc.close()
    return path


@pytest.fixture
def blank_pdf(tmp_path: Path) -> Path:
    path = tmp_path / "blank.pdf"
    doc = pymupdf.open()
    doc.new_page(width=400, height=300)
    doc.save(str(path))
    doc.close()
    return path
