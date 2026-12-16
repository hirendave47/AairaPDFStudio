#!/usr/bin/env python3
"""Generate the synthetic PDF fixtures used for manual testing and demos.

Usage: python3 Scripts/make_fixtures.py [output-directory]
"""

from __future__ import annotations

import sys
from pathlib import Path

import pymupdf

ROOT = Path(__file__).resolve().parent.parent
TARGET = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else ROOT / "Fixtures"


def text_report(path: Path) -> None:
    doc = pymupdf.open()
    for index in range(3):
        page = doc.new_page(width=595, height=842)
        page.insert_text((72, 90), "Quarterly Technical Report", fontsize=20)
        page.insert_text((72, 130), f"Section {index + 1}: revenue summary", fontsize=13)
        page.insert_text((72, 165),
                         "Gross amount 49694.92    Tax 130915.25    Total 399790.00",
                         fontsize=11)
        page.insert_text((72, 740), "UNSIGNED CORRECTED DRAFT", fontsize=12)
    doc.save(str(path))
    doc.close()


def ruled_invoice(path: Path) -> None:
    doc = pymupdf.open()
    page = doc.new_page(width=595, height=842)
    page.insert_text((72, 80), "TAX INVOICE", fontsize=18)
    rows = [
        ["Description", "Qty", "Rate", "Amount"],
        ["Widget", "2", "100.00", "200.00"],
        ["Gadget", "1", "49694.92", "49694.92"],
    ]
    widths = [240, 60, 100, 100]
    top, row_height = 120, 24
    for row_index, row in enumerate(rows):
        y = top + row_index * row_height
        page.draw_rect(pymupdf.Rect(72, y, 72 + sum(widths), y + row_height), width=0.7)
        x = 72
        for cell, width in zip(row, widths):
            page.insert_text((x + 4, y + 16), cell, fontsize=9)
            x += width
            page.draw_line(pymupdf.Point(x, y), pymupdf.Point(x, y + row_height), width=0.5)
    page.insert_text((72, 740), "UNSIGNED CORRECTED DRAFT", fontsize=12)
    doc.save(str(path))
    doc.close()


def scanned_copy(source: Path, destination: Path, dpi: int = 150) -> None:
    src = pymupdf.open(str(source))
    out = pymupdf.open()
    temp = destination.with_suffix(".jpg")
    for page in src:
        pix = page.get_pixmap(dpi=dpi)
        pix.save(str(temp), jpg_quality=85)
        target = out.new_page(width=page.rect.width, height=page.rect.height)
        target.insert_image(target.rect, filename=str(temp))
    src.close()
    out.save(str(destination))
    out.close()
    temp.unlink(missing_ok=True)


def hybrid_document(source_image_pdf: Path, destination: Path) -> None:
    """One native text page plus one embedded raster scan page."""
    out = pymupdf.open()
    p1 = out.new_page(width=595, height=842)
    p1.insert_text((72, 90), "Hybrid Summary Cover", fontsize=18)
    p1.insert_text((72, 130), "Page 1 has selectable native text; page 2 is scanned.", fontsize=11)
    src = pymupdf.open(str(source_image_pdf))
    out.insert_pdf(src, from_page=0, to_page=0)
    src.close()
    out.save(str(destination))
    out.close()


def fillable_form(path: Path) -> None:
    doc = pymupdf.open()
    page = doc.new_page(width=595, height=842)
    page.insert_text((72, 80), "Sample Request Form", fontsize=18)
    for idx, (label, field_name) in enumerate([("Full Name:", "full_name"), ("Department:", "department")]):
        y = 130 + idx * 52
        page.insert_text((72, y + 15), label, fontsize=11)
        widget = pymupdf.Widget()
        widget.field_name = field_name
        widget.field_type = pymupdf.PDF_WIDGET_TYPE_TEXT
        widget.rect = pymupdf.Rect(170, y, 450, y + 24)
        widget.field_value = ""
        page.add_widget(widget)
    doc.save(str(path))
    doc.close()


def encrypted_sample(source: Path, destination: Path) -> None:
    """Owner-restricted PDF with modification disallowed (empty user password)."""
    doc = pymupdf.open(str(source))
    perms = int(pymupdf.PDF_PERM_ACCESSIBILITY | pymupdf.PDF_PERM_PRINT)
    doc.save(
        str(destination),
        encryption=pymupdf.PDF_ENCRYPT_AES_256,
        owner_pw="fixture-owner-lock",
        user_pw="",
        permissions=perms,
    )
    doc.close()


def rotated_mixed(path: Path) -> None:
    doc = pymupdf.open()
    a4 = doc.new_page(width=595, height=842)
    a4.insert_text((72, 72), "Portrait page", fontsize=16)
    landscape = doc.new_page(width=842, height=595)
    landscape.insert_text((72, 72), "Landscape page", fontsize=16)
    landscape.set_rotation(90)
    doc.save(str(path))
    doc.close()


def multipage_financial_summary(path: Path) -> None:
    """Synthetic multi-page financial invoice with narrow cells, currency symbols, and CGST/SGST."""
    from calculations import calculate_document
    from table_layout import build_corrected_draft_pdf

    items = [
        {"description": f"Component Line #{i}", "quantity": 1, "unit_price": "12500.50",
         "tax_rate": 18, "page": 1 if i <= 15 else 2}
        for i in range(1, 28)
    ]
    calc = calculate_document({
        "currency": "INR",
        "tax_mode": "cgst_sgst",
        "rounding": "line",
        "round_off": True,
        "items": items,
    })
    build_corrected_draft_pdf(
        output_path=str(path),
        title="Multi-Page Financial Summary Fixture",
        subtitle="Synthetic unsigned fixture for regression testing",
        notes="Includes narrow cells, ₹ currency formatting, and reconciled CGST/SGST.",
        calc=calc,
        source_page_count=2,
    )


def main() -> int:
    TARGET.mkdir(parents=True, exist_ok=True)
    text_report(TARGET / "sample-report.pdf")
    ruled_invoice(TARGET / "sample-invoice.pdf")
    rotated_mixed(TARGET / "sample-mixed-orientation.pdf")
    scanned_copy(TARGET / "sample-invoice.pdf", TARGET / "sample-scanned-invoice.pdf")
    hybrid_document(TARGET / "sample-scanned-invoice.pdf", TARGET / "sample-hybrid.pdf")
    fillable_form(TARGET / "sample-form.pdf")
    encrypted_sample(TARGET / "sample-report.pdf", TARGET / "sample-encrypted.pdf")
    try:
        sys.path.insert(0, str(ROOT / "Resources" / "Python"))
        multipage_financial_summary(TARGET / "sample-multipage-financial.pdf")
    except Exception as exc:
        print(f"Skipping multipage financial fixture: {exc}")
    print(f"Wrote fixtures to {TARGET}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
