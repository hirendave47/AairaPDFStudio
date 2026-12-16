"""Regression tests for typography, layout constraints, scanned tables,
rotated/dense pages, categorized validation, and export gating.
"""

from __future__ import annotations

import json
import subprocess
import sys
from pathlib import Path

import pymupdf
import pytest

import main
from common import sha256_file
from layout_engine import analyze_page_layout
from layout_models import LayoutContainer, LayoutPadding
import typography
from validate_pdf import VALIDATION_CATEGORIES, validate_document


def _run_exec(tmp_path: Path, source: Path, operations: list[dict], name: str = "out.pdf", **args):
    output = tmp_path / name
    request = {
        "pdf": str(source),
        "output": str(output),
        "args": {"operations": operations, "job_dir": str(tmp_path / "job"), **args},
    }
    return main._execute(request), output


def _build_scanned_ruled_table_pdf(tmp_path: Path) -> tuple[Path, dict]:
    """Create a realistic scanned ruled invoice table with repeated numeric values."""
    src_path = tmp_path / "vector-table-src.pdf"
    doc = pymupdf.open()
    page = doc.new_page(width=595, height=842)
    page.insert_text((72, 70), "TAX INVOICE", fontsize=16, fontname="hebo")

    x0, y0, row_h = 60.0, 110.0, 22.0
    col_widths = [200.0, 70.0, 90.0, 90.0]  # Rate=[330..420], Amount=[420..510]
    rows = [
        ["Description", "Qty", "Rate", "Amount"],
        ["Processor A", "1 NOS", "46,694.92", "46,694.92"],
        ["Motherboard B", "1 NOS", "20,338.98", "20,338.98"],
        ["Memory Kit C", "1 NOS", "50,000.00", "50,000.00"],
        ["Power Supply D", "1 NOS", "13,135.59", "13,135.59"],
    ]
    for r_idx, row in enumerate(rows):
        y = y0 + r_idx * row_h
        page.draw_rect(pymupdf.Rect(x0, y, x0 + sum(col_widths), y + row_h), color=(0, 0, 0), width=0.8)
        cx = x0
        for c_idx, (val, cw) in enumerate(zip(row, col_widths)):
            align = 0 if c_idx == 0 else (1 if r_idx == 0 else 2)
            page.insert_textbox(
                pymupdf.Rect(cx + 3, y + 4, cx + cw - 3, y + row_h - 3),
                val,
                fontsize=9.0,
                fontname="hebo" if r_idx == 0 else "helv",
                align=align,
            )
            cx += cw
            if c_idx < len(col_widths) - 1:
                page.draw_line(pymupdf.Point(cx, y), pymupdf.Point(cx, y + row_h), color=(0, 0, 0), width=0.6)
    page.insert_text((60, 760), "Authorised Signatory", fontsize=10, fontname="helv")
    doc.save(str(src_path))
    doc.close()

    # Rasterize into scanned PDF
    src = pymupdf.open(str(src_path))
    scan_pdf = tmp_path / "scanned-table.pdf"
    out = pymupdf.open()
    png = tmp_path / "scan-table.png"
    src[0].get_pixmap(dpi=150).save(str(png))
    src.close()
    spage = out.new_page(width=595, height=842)
    spage.insert_image(spage.rect, filename=str(png))
    out.save(str(scan_pdf))
    out.close()

    # Deterministic OCR sidecar matching exact cell coordinates
    sidecar = {
        1: [
            {"text": "46,694.92", "rect": [368.0, 136.0, 415.0, 148.0], "confidence": 0.96,
             "words": [{"text": "46,694.92", "rect": [368.0, 136.0, 415.0, 148.0], "confidence": 0.96}]},
            {"text": "46,694.92", "rect": [458.0, 136.0, 505.0, 148.0], "confidence": 0.96,
             "words": [{"text": "46,694.92", "rect": [458.0, 136.0, 505.0, 148.0], "confidence": 0.96}]},
            {"text": "20,338.98", "rect": [368.0, 158.0, 415.0, 170.0], "confidence": 0.96,
             "words": [{"text": "20,338.98", "rect": [368.0, 158.0, 415.0, 170.0], "confidence": 0.96}]},
            {"text": "50,000.00", "rect": [368.0, 180.0, 415.0, 194.0], "confidence": 0.96,
             "words": [{"text": "50,000.00", "rect": [368.0, 180.0, 415.0, 194.0], "confidence": 0.96}]},
            {"text": "13,135.59", "rect": [368.0, 203.0, 415.0, 213.0], "confidence": 0.96,
             "words": [{"text": "13,135.59", "rect": [368.0, 203.0, 415.0, 213.0], "confidence": 0.96}]},
            {"text": "Authorised Signatory", "rect": [60.0, 748.0, 165.0, 762.0], "confidence": 0.96,
             "words": [{"text": "Authorised", "rect": [60.0, 748.0, 112.0, 762.0], "confidence": 0.96},
                       {"text": "Signatory", "rect": [114.0, 748.0, 165.0, 762.0], "confidence": 0.96}]},
        ]
    }
    return scan_pdf, sidecar


def test_typography_weights_metrics_and_currency_glyphs():
    for weight in ("regular", "medium", "semibold", "bold"):
        font = typography.resolve_font("sans", weight=weight, text="₹3,99,790.00 €100 £50 $25")
        assert font.has_all_glyphs("₹3,99,790.00 €100 £50 $25") == []
        assert font.ascender_ratio > 0.5
        assert font.text_width("₹100.00", 10.0) > 0.0

    # Narrow container rejects overflowing text cleanly rather than expanding or truncating silently
    narrow = LayoutContainer(
        id="narrow-cell",
        kind="table_cell",
        page=1,
        bounds=(100.0, 100.0, 136.0, 114.0),
        padding=LayoutPadding(1.0, 2.0, 1.0, 2.0),
        single_line=True,
    )
    font = typography.resolve_font("sans", weight="regular", text="Long Overflowing Text")
    fit_bad = typography.fit_text_in_container(
        "Long Overflowing Text Value",
        container=narrow,
        font=font,
        target_font_size=10.0,
        allow_shrink=True,
        min_font_size=5.5,
    )
    assert fit_bad.fits is False
    assert fit_bad.box.x0 >= narrow.bounds[0]
    assert fit_bad.box.x1 <= narrow.bounds[2]


def test_scanned_table_consistent_column_typography_and_border_containment(tmp_path):
    scan_pdf, sidecar = _build_scanned_ruled_table_pdf(tmp_path)
    original_sha = sha256_file(scan_pdf)
    sidecar_path = tmp_path / "job" / "sidecar.json"
    sidecar_path.parent.mkdir(parents=True, exist_ok=True)
    sidecar_path.write_text(
        json.dumps({"pages": {"1": {"lines": sidecar[1]}}}),
        encoding="utf-8",
    )

    result, output = _run_exec(
        tmp_path,
        scan_pdf,
        [
            {"id": "op-1", "type": "replace_text", "page": 1, "target_text": "46,694.92",
             "replacement_text": "49,694.92", "bbox": [368, 136, 415, 148], "align": 2},
            {"id": "op-2", "type": "replace_text", "page": 1, "target_text": "20,338.98",
             "replacement_text": "25,338.98", "bbox": [368, 158, 415, 170], "align": 2},
            {"id": "op-3", "type": "replace_text", "page": 1, "target_text": "50,000.00",
             "replacement_text": "70,000.00", "bbox": [368, 180, 415, 194], "align": 2},
            {"id": "op-4", "type": "replace_text", "page": 1, "target_text": "13,135.59",
             "replacement_text": "15,135.59", "bbox": [368, 203, 415, 213], "align": 2},
        ],
        ocr_sidecar=str(sidecar_path),
    )

    assert sha256_file(scan_pdf) == original_sha
    assert result["verification"]["status"] == "passed"
    assert result["verification"]["export_blocked"] is False
    # All 4 column operations must share consistent font size & weight (no random bold/size flips)
    sizes = [op["details"]["pages"][0]["font_size"] for op in result["operations"]]
    fonts = [op["details"]["pages"][0]["font"] for op in result["operations"]]
    assert max(sizes) - min(sizes) <= 1.0
    assert len(set(fonts)) == 1
    # Repeated value in Amount column ([458..505]) must remain untouched
    out_doc = pymupdf.open(str(output))
    try:
        txt = out_doc[0].get_text("text")
        assert "49,694.92" in txt
        assert "70,000.00" in txt
        assert "15,135.59" in txt
    finally:
        out_doc.close()


def test_long_replacement_in_narrow_cell_is_rejected_and_blocks_export(tmp_path):
    scan_pdf, sidecar = _build_scanned_ruled_table_pdf(tmp_path)
    sidecar_path = tmp_path / "job" / "sidecar.json"
    sidecar_path.parent.mkdir(parents=True, exist_ok=True)
    sidecar_path.write_text(json.dumps({"pages": {"1": {"lines": sidecar[1]}}}), encoding="utf-8")

    result, _ = _run_exec(
        tmp_path,
        scan_pdf,
        [{
            "id": "op-long",
            "type": "replace_text",
            "page": 1,
            "target_text": "46,694.92",
            "replacement_text": "123,456,789,012.99 EXTRA OVERFLOWING TEXT",
            "bbox": [368, 136, 415, 148],
            "align": 2,
        }],
        ocr_sidecar=str(sidecar_path),
    )
    assert result["operations"][0]["status"] == "warning"
    verify = result["verification"]
    assert verify["status"] == "failed"
    assert verify["export_blocked"] is True
    failed_ids = {c["id"] for c in verify["checks"] if c["status"] == "fail"}
    assert "text_overflow" in failed_ids
    assert set(verify["categories"].keys()) == set(VALIDATION_CATEGORIES)
    assert verify["categories"]["layout"]["status"] == "failed"


def test_overlapping_text_and_oob_text_fail_validation(tmp_path):
    pdf_path = tmp_path / "broken-layout.pdf"
    doc = pymupdf.open()
    page = doc.new_page(width=400, height=300)
    page.insert_text((72, 100), "First Line Overlapping", fontsize=12)
    page.insert_text((72, 102), "Second Colliding Text", fontsize=12)
    page.insert_text((360, 150), "OutOfPageBoundsTextRightEdge", fontsize=12)
    doc.save(str(pdf_path))
    doc.close()

    report = validate_document(str(pdf_path), {"page_count": 1})
    assert report["status"] == "failed"
    assert report["export_blocked"] is True
    failed = {c["id"]: c for c in report["checks"] if c["status"] == "fail"}
    assert "overlapping_text" in failed
    assert "page_bounds" in failed
    assert 1 in failed["overlapping_text"]["affected_pages"]


def test_rotated_and_dense_pages_and_currency_symbols(tmp_path):
    pdf_path = tmp_path / "rotated-dense.pdf"
    doc = pymupdf.open()
    p1 = doc.new_page(width=595, height=842)
    for i in range(18):
        p1.insert_text((60, 60 + i * 24), f"Line {i + 1}: dense paragraph content item", fontsize=10)
    p2 = doc.new_page(width=842, height=595)
    p2.insert_text((72, 72), "Rotated summary page", fontsize=14)
    p2.set_rotation(90)
    doc.save(str(pdf_path))
    doc.close()

    result, output = _run_exec(
        tmp_path,
        pdf_path,
        [
            {"id": "op-1", "type": "replace_text", "page": 1,
             "target_text": "Line 1: dense paragraph content item",
             "replacement_text": "Line 1: ₹1,30,915.25 (€1,400 / £1,200)"},
            {"id": "op-2", "type": "rotate_pages", "page": 2, "angle": 90},
        ],
    )
    assert result["verification"]["status"] == "passed"
    assert result["verification"]["export_blocked"] is False
    out_doc = pymupdf.open(str(output))
    try:
        assert "₹1,30,915.25" in out_doc[0].get_text("text")
        assert out_doc[1].rotation == 180
    finally:
        out_doc.close()


def test_signed_document_integrity_warning_and_corrected_draft_multipage_table(tmp_path):
    signed_like = tmp_path / "signed-like.pdf"
    doc = pymupdf.open()
    page = doc.new_page(width=595, height=842)
    page.insert_text((72, 80), "ISSUED INVOICE", fontsize=16)
    page.insert_text((72, 740), "Authorised Signatory", fontsize=10)
    doc.save(str(signed_like))
    doc.close()

    # Check layout_engine detects the visual authorization mark separately from crypto signatures
    opened = pymupdf.open(str(signed_like))
    layout = analyze_page_layout(opened[0], 1)
    opened.close()
    assert any(r.kind == "visual_signature" for r in layout.protected_regions)

    items = [
        {"description": f"Hardware Component #{i} with extended technical specification for wrapping check",
         "quantity": 1, "unit_price": "12500.50", "tax_rate": 18, "page": 1 if i <= 15 else 2}
        for i in range(1, 32)
    ]
    result, _ = _run_exec(
        tmp_path,
        signed_like,
        [
            {"id": "op-calc", "type": "recalculate_totals", "calculation": {
                "currency": "INR", "tax_mode": "cgst_sgst", "rounding": "line", "items": items
            }},
            {"id": "op-draft", "type": "generate_corrected_draft",
             "title": "Corrected Tax Invoice Revision",
             "subtitle": "Prepared for fresh authorisation",
             "notes": "Updated line item pricing across 2 pages.",
             "calculation": {"currency": "INR", "tax_mode": "cgst_sgst", "rounding": "line", "items": items}},
        ],
    )
    assert result["verification"]["status"] == "passed"
    draft_path = result["side_outputs"][0]
    draft_validation = validate_document(draft_path)
    assert draft_validation["status"] == "passed"
    assert draft_validation["export_blocked"] is False
    draft_doc = pymupdf.open(draft_path)
    try:
        assert draft_doc.page_count >= 2
        assert "UNSIGNED CORRECTED REVISION DRAFT" in draft_doc[0].get_text("text")
        assert "Fresh authorisation required" in draft_doc[-1].get_text("text")
    finally:
        draft_doc.close()


def test_headless_stdio_reports_categorized_validation_and_blocks_bad_financial(tmp_path):
    src = tmp_path / "simple.pdf"
    doc = pymupdf.open()
    p = doc.new_page(width=595, height=842)
    p.insert_text((72, 100), "Invoice Total: 100.00", fontsize=11)
    doc.save(str(src))
    doc.close()

    engine_dir = Path(__file__).resolve().parent.parent
    req = {
        "command": "execute",
        "pdf": str(src),
        "output": str(tmp_path / "out.pdf"),
        "args": {
            "job_dir": str(tmp_path / "job"),
            "operations": [{
                "id": "op-1",
                "type": "recalculate_totals",
                "calculation": {
                    "currency": "INR",
                    "tax_mode": "cgst_sgst",
                    "items": [{"description": "Item", "quantity": 1, "unit_price": "100.00", "tax_rate": 18}],
                    "expected_total": "999.00",
                },
            }],
        },
    }
    proc = subprocess.run(
        [sys.executable, str(engine_dir / "main.py")],
        input=json.dumps(req),
        capture_output=True,
        text=True,
        timeout=60,
    )
    assert proc.returncode == 0
    payload = json.loads(proc.stdout)
    verify = payload["data"]["verification"]
    assert verify["status"] == "failed"
    assert verify["export_blocked"] is True
    assert verify["categories"]["financial"]["status"] == "failed"
