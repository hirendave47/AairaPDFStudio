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


def rotated_mixed(path: Path) -> None:
    doc = pymupdf.open()
    a4 = doc.new_page(width=595, height=842)
    a4.insert_text((72, 72), "Portrait page", fontsize=16)
    landscape = doc.new_page(width=842, height=595)
    landscape.insert_text((72, 72), "Landscape page", fontsize=16)
    landscape.set_rotation(90)
    doc.save(str(path))
    doc.close()


def main() -> int:
    TARGET.mkdir(parents=True, exist_ok=True)
    text_report(TARGET / "sample-report.pdf")
    ruled_invoice(TARGET / "sample-invoice.pdf")
    rotated_mixed(TARGET / "sample-mixed-orientation.pdf")
    scanned_copy(TARGET / "sample-invoice.pdf", TARGET / "sample-scanned-invoice.pdf")
    print(f"Wrote fixtures to {TARGET}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
