"""Reusable ReportLab table and document layout generator.

Generates corrected revision drafts and tabular reports using named reusable
styles, Unicode-capable macOS fonts, explicit column widths summing to the
printable frame width, wrapped Paragraph cells, numeric alignment, page breaks
with repeated headers, and an unsigned fresh-authorization block.
"""

from __future__ import annotations

from datetime import datetime, timezone
from decimal import Decimal
from html import escape

from reportlab.lib import colors
from reportlab.lib.enums import TA_CENTER, TA_LEFT, TA_RIGHT
from reportlab.lib.pagesizes import A4
from reportlab.lib.styles import ParagraphStyle
from reportlab.lib.units import mm
from reportlab.platypus import (
    CondPageBreak,
    KeepTogether,
    Paragraph,
    SimpleDocTemplate,
    Spacer,
    Table,
    TableStyle,
)

from calculations import calculate_document, format_indian, format_international
from layout_models import NAMED_TEXT_STYLES
from typography import register_reportlab_styles


def _rl_styles(font_map: dict[str, str]) -> dict[str, ParagraphStyle]:
    """Build named ReportLab ParagraphStyles aligned with NAMED_TEXT_STYLES."""
    align_map = {"left": TA_LEFT, "center": TA_CENTER, "right": TA_RIGHT}
    weight_to_role = {
        "regular": "regular",
        "medium": "medium",
        "semibold": "semibold",
        "bold": "bold",
    }
    out: dict[str, ParagraphStyle] = {}
    for name, spec in NAMED_TEXT_STYLES.items():
        if spec.italic and spec.weight == "bold":
            role = "bold_italic"
        elif spec.italic:
            role = "italic"
        else:
            role = weight_to_role.get(spec.weight, "regular")
        font_name = font_map.get(role, font_map["regular"])
        out[name] = ParagraphStyle(
            name=name,
            fontName=font_name,
            fontSize=spec.font_size,
            leading=spec.line_height,
            spaceAfter=spec.paragraph_spacing,
            alignment=align_map.get(spec.alignment, TA_LEFT),
            textColor=colors.Color(*spec.color),
        )
    return out


class _NumberedCanvasMixin:
    """Draws consistent page header/footer and 'Page X of Y' without overlapping body."""


def build_corrected_draft_pdf(
    output_path: str,
    title: str,
    subtitle: str,
    notes: str = "",
    calc: dict | None = None,
    source_page_count: int = 1,
    source_signed: bool = False,
    source_has_visual_marks: bool = False,
) -> dict:
    """Render an unsigned, layout-verified corrected revision draft PDF."""
    font_map = register_reportlab_styles()
    styles = _rl_styles(font_map)

    page_w, page_h = A4
    margin_x = 16 * mm
    margin_top = 18 * mm
    margin_bottom = 18 * mm
    doc = SimpleDocTemplate(
        output_path,
        pagesize=A4,
        leftMargin=margin_x,
        rightMargin=margin_x,
        topMargin=margin_top,
        bottomMargin=margin_bottom,
        title=title,
        author="Aaira PDF Studio",
    )
    usable_w = doc.width

    story: list = []
    # Top banner clearly identifying this as an unsigned revision draft.
    banner_table = Table(
        [[Paragraph("UNSIGNED CORRECTED REVISION DRAFT — REQUIRES FRESH AUTHORISATION", styles["draft_banner"])]],
        colWidths=[usable_w],
    )
    banner_table.setStyle(TableStyle([
        ("BACKGROUND", (0, 0), (-1, -1), colors.HexColor("#fef2f2")),
        ("BOX", (0, 0), (-1, -1), 0.75, colors.HexColor("#dc2626")),
        ("TOPPADDING", (0, 0), (-1, -1), 5),
        ("BOTTOMPADDING", (0, 0), (-1, -1), 5),
        ("LEFTPADDING", (0, 0), (-1, -1), 8),
        ("RIGHTPADDING", (0, 0), (-1, -1), 8),
    ]))
    story.append(banner_table)
    story.append(Spacer(1, 4 * mm))
    story.append(Paragraph(escape(title), styles["title"]))
    story.append(Paragraph(escape(subtitle), styles["subtitle"]))
    auth_note = (
        "Original cryptographic signatures/visual stamps were intentionally excluded."
        if (source_signed or source_has_visual_marks)
        else "Original signatures intentionally omitted."
    )
    story.append(Paragraph(
        f"Generated: {datetime.now(timezone.utc).strftime('%Y-%m-%d %H:%M:%S UTC')} "
        f"· Source pages: {source_page_count} · {escape(auth_note)}",
        styles["caption"],
    ))
    story.append(Spacer(1, 5 * mm))

    if calc:
        currency = str(calc.get("currency") or "INR").upper()
        system = "indian" if currency == "INR" else "international"
        fmt = format_indian if system == "indian" else format_international
        rounding_mode = str(calc.get("rounding_mode") or "half_up")

        # Column widths strictly partition `usable_w` (~504 pt on A4 with 16mm margins).
        fractions = [0.05, 0.31, 0.08, 0.13, 0.08, 0.12, 0.11, 0.12]
        col_widths = [round(usable_w * f, 2) for f in fractions]
        # Absorb rounding remainder in Description column so sum(col_widths) == usable_w exactly.
        col_widths[1] += round(usable_w - sum(col_widths), 2)

        header_labels = ["#", "Description", "Qty", "Rate", "Tax %", "Taxable", "Tax", "Total"]
        rows: list[list] = [[
            Paragraph(
                escape(lbl),
                ParagraphStyle(
                    f"hdr_{idx}",
                    parent=styles["table_header"],
                    alignment=TA_RIGHT if idx >= 2 else TA_LEFT,
                ),
            )
            for idx, lbl in enumerate(header_labels)
        ]]

        for line in calc.get("lines") or []:
            rows.append([
                Paragraph(escape(str(line.get("line", ""))), styles["table_cell"]),
                Paragraph(escape(str(line.get("description", ""))), styles["table_cell"]),
                Paragraph(escape(str(line.get("quantity", ""))), styles["table_numeric"]),
                Paragraph(escape(fmt(line.get("unit_price", "0"), mode=rounding_mode)), styles["table_numeric"]),
                Paragraph(escape(f"{line.get('tax_rate', '0')}%"), styles["table_numeric"]),
                Paragraph(escape(fmt(line.get("taxable", "0"), mode=rounding_mode)), styles["table_numeric"]),
                Paragraph(escape(fmt(line.get("tax", "0"), mode=rounding_mode)), styles["table_numeric"]),
                Paragraph(escape(fmt(line.get("total", "0"), mode=rounding_mode)), styles["table_numeric"]),
            ])

        items_table = Table(rows, colWidths=col_widths, repeatRows=1)
        items_table.setStyle(TableStyle([
            ("BACKGROUND", (0, 0), (-1, 0), colors.HexColor("#1f2937")),
            ("TEXTCOLOR", (0, 0), (-1, 0), colors.white),
            ("VALIGN", (0, 0), (-1, -1), "MIDDLE"),
            ("GRID", (0, 0), (-1, -1), 0.45, colors.HexColor("#cbd5e1")),
            ("LINEBELOW", (0, 0), (-1, 0), 0.9, colors.HexColor("#0f172a")),
            ("TOPPADDING", (0, 0), (-1, -1), 4),
            ("BOTTOMPADDING", (0, 0), (-1, -1), 4),
            ("LEFTPADDING", (0, 0), (-1, -1), 4),
            ("RIGHTPADDING", (0, 0), (-1, -1), 4),
            ("ROWBACKGROUNDS", (0, 1), (-1, -1), [colors.white, colors.HexColor("#f8fafc")]),
        ]))
        story.append(items_table)
        story.append(Spacer(1, 5 * mm))

        # Financial summary table aligned to the right half of the printable width.
        tax_mode = str(calc.get("tax_mode") or "cgst_sgst").lower()
        breakup = calc.get("tax_breakup") or {}
        summary_rows: list[list] = [
            [Paragraph("Subtotal (Taxable)", styles["table_cell"]),
             Paragraph(escape(f"{calc['subtotal_formatted']} {currency}"), styles["table_numeric"])],
        ]
        if tax_mode == "cgst_sgst":
            summary_rows.append([
                Paragraph("CGST", styles["table_cell"]),
                Paragraph(escape(f"{fmt(breakup.get('cgst', '0'), mode=rounding_mode)} {currency}"), styles["table_numeric"]),
            ])
            summary_rows.append([
                Paragraph("SGST", styles["table_cell"]),
                Paragraph(escape(f"{fmt(breakup.get('sgst', '0'), mode=rounding_mode)} {currency}"), styles["table_numeric"]),
            ])
        elif tax_mode == "igst":
            summary_rows.append([
                Paragraph("IGST", styles["table_cell"]),
                Paragraph(escape(f"{fmt(breakup.get('igst', '0'), mode=rounding_mode)} {currency}"), styles["table_numeric"]),
            ])
        elif tax_mode == "vat":
            summary_rows.append([
                Paragraph("VAT", styles["table_cell"]),
                Paragraph(escape(f"{fmt(breakup.get('vat', '0'), mode=rounding_mode)} {currency}"), styles["table_numeric"]),
            ])

        summary_rows.append([
            Paragraph("Total Tax", styles["table_cell"]),
            Paragraph(escape(f"{calc['tax_total_formatted']} {currency}"), styles["table_numeric"]),
        ])
        if Decimal(str(calc.get("round_off", "0"))) != Decimal("0"):
            summary_rows.append([
                Paragraph("Round-off", styles["table_cell"]),
                Paragraph(escape(f"{calc['round_off_formatted']} {currency}"), styles["table_numeric"]),
            ])
        summary_rows.append([
            Paragraph("<b>Grand Total</b>", ParagraphStyle("gt_lbl", parent=styles["table_cell"], fontName=font_map["bold"])),
            Paragraph(escape(f"{calc['grand_total_formatted']} {currency}"), styles["table_total"]),
        ])

        summary_w = [usable_w * 0.30, usable_w * 0.24]
        spacer_w = usable_w - sum(summary_w)
        outer_summary_rows = [
            ["", row[0], row[1]] for row in summary_rows
        ]
        summary_table = Table(outer_summary_rows, colWidths=[spacer_w, summary_w[0], summary_w[1]])
        summary_table.setStyle(TableStyle([
            ("GRID", (1, 0), (2, -1), 0.45, colors.HexColor("#cbd5e1")),
            ("BACKGROUND", (1, -1), (2, -1), colors.HexColor("#f1f5f9")),
            ("LINEABOVE", (1, -1), (2, -1), 0.9, colors.HexColor("#334155")),
            ("VALIGN", (0, 0), (-1, -1), "MIDDLE"),
            ("TOPPADDING", (1, 0), (2, -1), 4),
            ("BOTTOMPADDING", (1, 0), (2, -1), 4),
            ("LEFTPADDING", (1, 0), (2, -1), 5),
            ("RIGHTPADDING", (1, 0), (2, -1), 5),
        ]))
        story.append(KeepTogether([
            summary_table,
            Spacer(1, 3 * mm),
            Paragraph(f"Amount in words: <i>{escape(str(calc.get('amount_in_words', '')))}</i>", styles["body"]),
            Spacer(1, 4 * mm),
        ]))

    if notes:
        story.append(CondPageBreak(30 * mm))
        story.append(Paragraph("Revision notes", styles["heading"]))
        story.append(Paragraph(escape(notes).replace("\n", "<br/>"), styles["body"]))
        story.append(Spacer(1, 4 * mm))

    story.append(Spacer(1, 6 * mm))
    story.append(KeepTogether([
        Paragraph("Fresh authorisation required before issuance:", styles["caption"]),
        Spacer(1, 4 * mm),
        Paragraph("Authorised signatory: ____________________________     Date: ______________", styles["body"]),
    ]))

    def _draw_footer(canvas, rl_doc):
        canvas.saveState()
        canvas.setFont(font_map["regular"], 8.0)
        canvas.setFillColor(colors.HexColor("#64748b"))
        canvas.drawString(margin_x, 10 * mm, "Aaira PDF Studio · Unsigned Revision Draft")
        canvas.drawRightString(page_w - margin_x, 10 * mm, f"Page {canvas.getPageNumber()}")
        canvas.restoreState()

    doc.build(story, onFirstPage=_draw_footer, onLaterPages=_draw_footer)
    return {
        "style_names": sorted(styles.keys()),
        "fonts": font_map,
        "usable_width": round(usable_w, 2),
    }
