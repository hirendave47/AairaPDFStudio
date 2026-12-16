"""Deterministic document layout analysis separated from raw OCR recognition.

Provides:
- Read-only table gridline detection (vector rulings via PyMuPDF drawings and
  scanned rulings via OpenCV when installed or NumPy projection fallback).
- Independent paragraph, section, table, column/row/cell, and protected-region
  extraction.
- Cell containment resolution and column-consistent typography inference so
  edits inside tables respect column dividers and share consistent styling.
"""

from __future__ import annotations

import re
from statistics import median

import numpy as np
import pymupdf

from layout_models import (
    DocumentSection,
    DocumentTable,
    FontWeight,
    LayoutContainer,
    LayoutPadding,
    PageLayout,
    ParagraphBlock,
    ProtectedRegion,
    TableCellSpec,
    TableColumnSpec,
    TableRowSpec,
)

_NUMERIC_RE = re.compile(r"^[+-]?(?:₹|\$|€|£|INR|USD|EUR|GBP)?\s*[\d,]+(?:\.\d+)?%?$", re.IGNORECASE)
_AUTH_KEYWORDS = (
    "authorised signatory",
    "authorized signatory",
    "digitally signed",
    "digital signature",
    "authorised signature",
    "authorized signature",
    "seal & signature",
    "stamp & signature",
    "common seal",
)


def _cluster_positions(values: list[float], tolerance: float = 3.0) -> list[float]:
    if not values:
        return []
    ordered = sorted(values)
    clusters: list[list[float]] = [[ordered[0]]]
    for val in ordered[1:]:
        if abs(val - clusters[-1][-1]) <= tolerance:
            clusters[-1].append(val)
        else:
            clusters.append([val])
    return [round(sum(c) / len(c), 2) for c in clusters]


def detect_vector_rules(page: pymupdf.Page, min_v_len: float = 22.0, min_h_len: float = 40.0) -> tuple[list[float], list[float], list[tuple[float, float, float, float]]]:
    """Extract vertical and horizontal ruling coordinates and stroked boxes from native vector drawings."""
    xs: list[float] = []
    ys: list[float] = []
    boxes: list[tuple[float, float, float, float]] = []
    try:
        drawings = page.get_drawings() or []
    except Exception:
        return [], [], []

    for drawing in drawings:
        rect = drawing.get("rect")
        if rect is not None and rect.width >= min_h_len and rect.height >= min_v_len:
            boxes.append((float(rect.x0), float(rect.y0), float(rect.x1), float(rect.y1)))
        for item in drawing.get("items", []):
            kind = item[0]
            if kind == "l":
                p1, p2 = item[1], item[2]
                dx = abs(p1.x - p2.x)
                dy = abs(p1.y - p2.y)
                if dx <= 1.8 and dy >= min_v_len:
                    xs.append((float(p1.x) + float(p2.x)) / 2.0)
                elif dy <= 1.8 and dx >= min_h_len:
                    ys.append((float(p1.y) + float(p2.y)) / 2.0)
            elif kind == "re":
                r = item[1]
                if r.width >= min_h_len and r.height >= 4.0:
                    xs.extend([float(r.x0), float(r.x1)])
                    ys.extend([float(r.y0), float(r.y1)])
    return _cluster_positions(xs, 2.5), _cluster_positions(ys, 2.5), boxes


def _detect_scanned_rules_opencv(gray: np.ndarray, scale: float, min_v_len: float, min_h_len: float) -> tuple[list[float], list[float]] | None:
    try:
        import cv2
    except ImportError:
        return None
    inv = cv2.adaptiveThreshold(gray, 255, cv2.ADAPTIVE_THRESH_MEAN_C, cv2.THRESH_BINARY_INV, 15, 10)
    v_len = max(12, int(round(min_v_len * scale)))
    h_len = max(20, int(round(min_h_len * scale)))
    v_kernel = cv2.getStructuringElement(cv2.MORPH_RECT, (1, v_len))
    h_kernel = cv2.getStructuringElement(cv2.MORPH_RECT, (h_len, 1))
    v_mask = cv2.morphologyEx(inv, cv2.MORPH_OPEN, v_kernel)
    h_mask = cv2.morphologyEx(inv, cv2.MORPH_OPEN, h_kernel)
    xs = [float(x) / scale for x in np.where(v_mask.sum(axis=0) > v_len * 200)[0]]
    ys = [float(y) / scale for y in np.where(h_mask.sum(axis=1) > h_len * 200)[0]]
    return _cluster_positions(xs, 3.0), _cluster_positions(ys, 3.0)


def _detect_scanned_rules_numpy(gray: np.ndarray, scale: float, min_v_len: float, min_h_len: float) -> tuple[list[float], list[float]]:
    """Fallback vertical/horizontal table ruling detection using NumPy run-length projection."""
    dark = gray < 155
    height, width = dark.shape
    min_v_px = max(14, int(round(min_v_len * scale)))
    min_h_px = max(24, int(round(min_h_len * scale)))

    # Measure longest contiguous vertical dark run per column (fast sliding check via diff/cumsum or sampled rows).
    v_xs: list[float] = []
    col_counts = dark.sum(axis=0)
    for x in np.where(col_counts >= min_v_px)[0]:
        col = dark[:, x]
        # Compute max run length in column
        padded = np.concatenate(([False], col, [False]))
        diffs = np.diff(padded.astype(np.int8))
        starts = np.where(diffs == 1)[0]
        ends = np.where(diffs == -1)[0]
        if len(starts) and int((ends - starts).max()) >= min_v_px:
            v_xs.append(float(x) / scale)

    h_ys: list[float] = []
    row_counts = dark.sum(axis=1)
    for y in np.where(row_counts >= min_h_px)[0]:
        row = dark[y, :]
        padded = np.concatenate(([False], row, [False]))
        diffs = np.diff(padded.astype(np.int8))
        starts = np.where(diffs == 1)[0]
        ends = np.where(diffs == -1)[0]
        if len(starts) and int((ends - starts).max()) >= min_h_px:
            h_ys.append(float(y) / scale)

    return _cluster_positions(v_xs, 3.0), _cluster_positions(h_ys, 3.0)


def detect_scanned_rules(page: pymupdf.Page, dpi: int = 120,
                         min_v_len: float = 28.0, min_h_len: float = 60.0) -> tuple[list[float], list[float]]:
    """Read-only ruling detection on a scanned page via OpenCV or NumPy projection."""
    if page.rect.width <= 0 or page.rect.height <= 0:
        return [], []
    pix = page.get_pixmap(dpi=dpi, colorspace=pymupdf.csGRAY, alpha=False)
    if pix.width < 16 or pix.height < 16:
        return [], []
    scale = pix.width / max(1.0, page.rect.width)
    gray = np.frombuffer(pix.samples, dtype=np.uint8).reshape(pix.height, pix.width)
    cv_res = _detect_scanned_rules_opencv(gray, scale, min_v_len=min_v_len, min_h_len=min_h_len)
    if cv_res is not None:
        return cv_res
    return _detect_scanned_rules_numpy(gray, scale, min_v_len=min_v_len, min_h_len=min_h_len)


def _group_lines_into_rows(lines: list[dict]) -> list[list[dict]]:
    non_empty = [ln for ln in lines if (ln.get("text") or "").strip()]
    non_empty.sort(key=lambda ln: (((ln["rect"][1] + ln["rect"][3]) / 2.0), ln["rect"][0]))
    rows: list[list[dict]] = []
    anchors: list[tuple[float, float]] = []
    for line in non_empty:
        r = line["rect"]
        mid_y = (r[1] + r[3]) / 2.0
        h = max(4.0, r[3] - r[1])
        if rows:
            anchor_y, ref_h = anchors[-1]
            tol = max(4.5, min(ref_h, h) * 0.55)
            if abs(mid_y - anchor_y) <= tol:
                n = len(rows[-1])
                anchors[-1] = ((anchor_y * n + mid_y) / (n + 1), (ref_h * n + h) / (n + 1))
                rows[-1].append(line)
                continue
        rows.append([line])
        anchors.append((mid_y, h))
    for row in rows:
        row.sort(key=lambda ln: ln["rect"][0])
    return rows


def _extract_native_tables(page: pymupdf.Page, page_number: int,
                           v_rules: list[float], h_rules: list[float]) -> list[DocumentTable]:
    tables: list[DocumentTable] = []
    try:
        finder = page.find_tables()
        found = list(finder.tables) if finder else []
    except Exception:
        found = []

    for idx, tbl in enumerate(found, start=1):
        bbox = tuple(float(v) for v in tbl.bbox)
        raw_rows = tbl.extract() or []
        col_xs: list[float] = []
        row_ys: list[float] = []
        cells: list[TableCellSpec] = []
        try:
            for r_idx, row in enumerate(tbl.rows):
                row_ys.extend([float(row.bbox[1]), float(row.bbox[3])])
                for c_idx, cell_rect in enumerate(row.cells):
                    if cell_rect is None:
                        continue
                    col_xs.extend([float(cell_rect[0]), float(cell_rect[2])])
                    text = ""
                    if r_idx < len(raw_rows) and c_idx < len(raw_rows[r_idx]):
                        text = (raw_rows[r_idx][c_idx] or "").strip()
                    is_num = bool(_NUMERIC_RE.match(text)) if text else False
                    cells.append(TableCellSpec(
                        row=r_idx,
                        col=c_idx,
                        bounds=(float(cell_rect[0]), float(cell_rect[1]), float(cell_rect[2]), float(cell_rect[3])),
                        text=text,
                        alignment="right" if is_num else "left",
                        style_name="table_header" if r_idx == 0 else ("table_numeric" if is_num else "table_cell"),
                    ))
        except Exception:
            pass
        ux = _cluster_positions(col_xs or [v for v in v_rules if bbox[0] - 2 <= v <= bbox[2] + 2], 2.0)
        uy = _cluster_positions(row_ys or [h for h in h_rules if bbox[1] - 2 <= h <= bbox[3] + 2], 2.0)
        cols = [
            TableColumnSpec(index=i, x0=ux[i], x1=ux[i + 1])
            for i in range(max(0, len(ux) - 1))
        ]
        rows = [
            TableRowSpec(index=i, y0=uy[i], y1=uy[i + 1], is_header=(i == 0))
            for i in range(max(0, len(uy) - 1))
        ]
        tables.append(DocumentTable(
            id=f"p{page_number}-table-{idx}",
            page=page_number,
            bounds=bbox,
            columns=cols,
            rows=rows,
            cells=cells,
            has_borders=bool(ux and uy),
            vertical_rules=ux,
            horizontal_rules=uy,
            source="pymupdf_find_tables",
        ))
    return tables


def _build_scanned_table_from_rules(page_number: int, page_rect: pymupdf.Rect,
                                    v_rules: list[float], h_rules: list[float],
                                    ocr_lines: list[dict] | None) -> list[DocumentTable]:
    if len(v_rules) < 2 or len(h_rules) < 2:
        return []
    bx0, bx1 = v_rules[0], v_rules[-1]
    by0, by1 = h_rules[0], h_rules[-1]
    if bx1 - bx0 < 40 or by1 - by0 < 20:
        return []

    cols: list[TableColumnSpec] = []
    for i in range(len(v_rules) - 1):
        cx0, cx1 = v_rules[i], v_rules[i + 1]
        if cx1 - cx0 < 6.0:
            continue
        col_lines: list[dict] = []
        if ocr_lines:
            for ln in ocr_lines:
                lr = ln["rect"]
                mx = (lr[0] + lr[2]) / 2.0
                my = (lr[1] + lr[3]) / 2.0
                if cx0 <= mx <= cx1 and by0 <= my <= by1:
                    col_lines.append(ln)
        numeric_hits = sum(1 for ln in col_lines if _NUMERIC_RE.match((ln.get("text") or "").strip()))
        is_num = bool(col_lines) and numeric_hits >= max(1, len(col_lines) // 2)
        heights = [max(4.0, ln["rect"][3] - ln["rect"][1]) for ln in col_lines]
        inferred_size = round(min(24.0, max(6.0, median(heights) * 0.85)), 1) if heights else None
        cols.append(TableColumnSpec(
            index=len(cols),
            x0=cx0,
            x1=cx1,
            alignment="right" if is_num else "left",
            is_numeric=is_num,
            style_name="table_numeric" if is_num else "table_cell",
            inferred_font_size=inferred_size,
        ))

    rows: list[TableRowSpec] = []
    for i in range(len(h_rules) - 1):
        ry0, ry1 = h_rules[i], h_rules[i + 1]
        if ry1 - ry0 < 6.0:
            continue
        rows.append(TableRowSpec(index=len(rows), y0=ry0, y1=ry1, is_header=(len(rows) == 0)))

    cells: list[TableCellSpec] = []
    if ocr_lines and cols and rows:
        for row in rows:
            for col in cols:
                texts = []
                for ln in ocr_lines:
                    lr = ln["rect"]
                    mx, my = (lr[0] + lr[2]) / 2.0, (lr[1] + lr[3]) / 2.0
                    if col.x0 <= mx <= col.x1 and row.y0 <= my <= row.y1:
                        texts.append(ln.get("text", "").strip())
                if texts:
                    cells.append(TableCellSpec(
                        row=row.index,
                        col=col.index,
                        bounds=(col.x0, row.y0, col.x1, row.y1),
                        text=" ".join(texts),
                        alignment="center" if row.is_header else col.alignment,
                        style_name="table_header" if row.is_header else col.style_name,
                    ))

    if not cols:
        return []
    return [DocumentTable(
        id=f"p{page_number}-table-1",
        page=page_number,
        bounds=(bx0, by0, bx1, by1),
        columns=cols,
        rows=rows,
        cells=cells,
        has_borders=True,
        vertical_rules=v_rules,
        horizontal_rules=h_rules,
        source="ocr_plus_rules",
    )]


def detect_protected_regions(page: pymupdf.Page, page_number: int,
                             ocr_lines: list[dict] | None = None) -> list[ProtectedRegion]:
    """Identify cryptographic signature widgets and visual authorization marks/stamps."""
    regions: list[ProtectedRegion] = []
    sig_idx = 0
    try:
        for widget in page.widgets() or []:
            if getattr(widget, "field_type", None) == pymupdf.PDF_WIDGET_TYPE_SIGNATURE:
                sig_idx += 1
                r = widget.rect
                regions.append(ProtectedRegion(
                    id=f"p{page_number}-cryptosig-{sig_idx}",
                    page=page_number,
                    kind="cryptographic_signature",
                    bounds=(float(r.x0), float(r.y0), float(r.x1), float(r.y1)),
                    reason=f"Cryptographic signature field '{widget.field_name or 'Signature'}'",
                ))
    except Exception:
        pass

    # Scan native lines and OCR lines for visual authorization marks (distinct from cryptographic signatures).
    text_entries: list[tuple[str, tuple[float, float, float, float]]] = []
    try:
        for block in page.get_text("dict").get("blocks", []):
            for line in block.get("lines", []):
                txt = "".join(span.get("text", "") for span in line.get("spans", [])).strip()
                if txt:
                    bb = line["bbox"]
                    text_entries.append((txt, (float(bb[0]), float(bb[1]), float(bb[2]), float(bb[3]))))
    except Exception:
        pass
    for ln in ocr_lines or []:
        txt = (ln.get("text") or "").strip()
        r = ln.get("rect")
        if txt and r and len(r) == 4:
            text_entries.append((txt, (float(r[0]), float(r[1]), float(r[2]), float(r[3]))))

    mark_idx = 0
    for txt, rect in text_entries:
        lowered = txt.lower()
        if any(kw in lowered for kw in _AUTH_KEYWORDS):
            mark_idx += 1
            kind = "stamp" if ("seal" in lowered or "stamp" in lowered) else "visual_signature"
            # Expand upward slightly to protect handwritten signature / round seal above the label.
            expanded = (
                max(0.0, rect[0] - 12.0),
                max(0.0, rect[1] - 42.0),
                min(float(page.rect.width), rect[2] + 12.0),
                min(float(page.rect.height), rect[3] + 6.0),
            )
            regions.append(ProtectedRegion(
                id=f"p{page_number}-vmark-{mark_idx}",
                page=page_number,
                kind=kind,
                bounds=expanded,
                reason=f"Visual authorization mark near '{txt[:48]}'",
            ))
    return regions


def analyze_page_layout(page: pymupdf.Page, page_number: int,
                        ocr_lines: list[dict] | None = None,
                        dpi: int = 120) -> PageLayout:
    """Build deterministic PageLayout separated from raw OCR lines."""
    width = float(page.rect.width)
    height = float(page.rect.height)
    has_native = bool(page.get_text("text").strip())

    v_rules, h_rules, _ = detect_vector_rules(page)
    tables: list[DocumentTable] = []
    paragraphs: list[ParagraphBlock] = []
    sections: list[DocumentSection] = []
    containers: list[LayoutContainer] = [
        LayoutContainer(
            id=f"p{page_number}-body",
            kind="page_body",
            page=page_number,
            bounds=(18.0, 18.0, max(36.0, width - 18.0), max(36.0, height - 18.0)),
            padding=LayoutPadding(4.0, 4.0, 4.0, 4.0),
            style_name="body",
        )
    ]

    if has_native:
        tables = _extract_native_tables(page, page_number, v_rules, h_rules)
        try:
            page_dict = page.get_text("dict")
            para_idx = 0
            for block in page_dict.get("blocks", []):
                if block.get("type") != 0:
                    continue
                lines = block.get("lines") or []
                txt = "\n".join(
                    "".join(span.get("text", "") for span in ln.get("spans", []))
                    for ln in lines
                ).strip()
                if not txt:
                    continue
                para_idx += 1
                bb = tuple(float(v) for v in block["bbox"])
                sizes = [
                    float(span.get("size") or 10.0)
                    for ln in lines
                    for span in ln.get("spans", [])
                    if (span.get("text") or "").strip()
                ]
                med_size = median(sizes) if sizes else 10.0
                style_name = "title" if med_size >= 16.0 else ("heading" if med_size >= 12.0 else "body")
                paragraphs.append(ParagraphBlock(
                    id=f"p{page_number}-para-{para_idx}",
                    page=page_number,
                    bounds=bb,
                    text=txt,
                    style_name=style_name,
                    line_count=len(lines),
                ))
        except Exception:
            pass
    else:
        sv, sh = detect_scanned_rules(page, dpi=dpi)
        v_rules = sorted(set(v_rules + sv))
        h_rules = sorted(set(h_rules + sh))
        tables = _build_scanned_table_from_rules(page_number, page.rect, v_rules, h_rules, ocr_lines)

    for tbl in tables:
        containers.append(LayoutContainer(
            id=tbl.id,
            kind="table",
            page=page_number,
            bounds=tbl.bounds,
            padding=LayoutPadding(0.0, 0.0, 0.0, 0.0),
            style_name="table_cell",
        ))
        for cell in tbl.cells:
            containers.append(cell.to_container(tbl.id, page_number))

    protected = detect_protected_regions(page, page_number, ocr_lines=ocr_lines)
    for region in protected:
        containers.append(LayoutContainer(
            id=region.id,
            kind="protected",
            page=page_number,
            bounds=region.bounds,
            padding=LayoutPadding(0.0, 0.0, 0.0, 0.0),
        ))

    if paragraphs:
        current_title = paragraphs[0].text.splitlines()[0][:80]
        sections.append(DocumentSection(
            id=f"p{page_number}-sec-1",
            title=current_title,
            page=page_number,
            bounds=(18.0, 18.0, max(36.0, width - 18.0), max(36.0, height - 18.0)),
            paragraph_ids=[p.id for p in paragraphs],
            table_ids=[t.id for t in tables],
        ))

    return PageLayout(
        page=page_number,
        width=width,
        height=height,
        containers=containers,
        paragraphs=paragraphs,
        sections=sections,
        tables=tables,
        protected_regions=protected,
        vertical_rules=v_rules,
        horizontal_rules=h_rules,
    )


def resolve_permitted_region(
    layout: PageLayout,
    target_rect: pymupdf.Rect,
    explicit_bbox: list[float] | tuple[float, float, float, float] | None = None,
    page_margin: float = 8.0,
) -> LayoutContainer:
    """Resolve the strict permitted layout container around a target edit rectangle.

    Clamps horizontally and vertically against detected table cell borders or
    adjacent vertical/horizontal rulings so text can never cross a table border.
    """
    cx = (target_rect.x0 + target_rect.x1) / 2.0
    cy = (target_rect.y0 + target_rect.y1) / 2.0

    # 1. Exact matching table cell from deterministic/detected table layout.
    for tbl in layout.tables:
        for cell in tbl.cells:
            b = cell.bounds
            if b[0] <= cx <= b[2] and b[1] <= cy <= b[3]:
                return LayoutContainer(
                    id=f"{tbl.id}-cell-{cell.row}-{cell.col}",
                    kind="table_cell",
                    page=layout.page,
                    bounds=b,
                    padding=cell.padding,
                    style_name=cell.style_name,
                    single_line=True,
                )

    # 2. Clamp against nearest surrounding vertical & horizontal rulings on the page.
    x0 = page_margin
    x1 = max(page_margin + 10.0, layout.width - page_margin)
    y0 = page_margin
    y1 = max(page_margin + 10.0, layout.height - page_margin)

    left_rules = [vx for vx in layout.vertical_rules if vx <= cx]
    right_rules = [vx for vx in layout.vertical_rules if vx >= cx]
    if left_rules:
        x0 = max(x0, max(left_rules))
    if right_rules:
        x1 = min(x1, min(right_rules))

    top_rules = [hy for hy in layout.horizontal_rules if hy <= cy]
    bottom_rules = [hy for hy in layout.horizontal_rules if hy >= cy]
    if top_rules:
        # Only clamp vertically if horizontal rulings form a plausible row band (<= 48pt).
        cand_y0 = max(top_rules)
        if cy - cand_y0 <= 48.0:
            y0 = max(y0, cand_y0)
    if bottom_rules:
        cand_y1 = min(bottom_rules)
        if cand_y1 - cy <= 48.0:
            y1 = min(y1, cand_y1)

    if explicit_bbox is not None and len(explicit_bbox) == 4:
        ex0, ey0, ex1, ey1 = (float(v) for v in explicit_bbox)
        # Keep within explicit bbox (with slight vertical room for ascenders/descenders if cell isn't ruled).
        if not left_rules:
            x0 = max(x0, ex0 - 1.0)
        if not right_rules:
            x1 = min(x1, ex1 + 1.0)
        if not top_rules:
            y0 = max(y0, ey0 - 1.5)
        if not bottom_rules:
            y1 = min(y1, ey1 + 2.0)

    if x1 <= x0 + 4.0:
        x0, x1 = float(target_rect.x0), float(target_rect.x1)
    if y1 <= y0 + 4.0:
        y0, y1 = float(target_rect.y0), float(target_rect.y1)

    is_ruled_cell = bool(left_rules and right_rules and (x1 - x0) < layout.width * 0.7)
    return LayoutContainer(
        id=f"p{layout.page}-resolved-{int(round(cx))}-{int(round(cy))}",
        kind="table_cell" if is_ruled_cell else "paragraph",
        page=layout.page,
        bounds=(x0, y0, x1, y1),
        padding=LayoutPadding(top=1.0, right=2.0, bottom=1.0, left=2.0),
        single_line=is_ruled_cell,
    )


def infer_column_typography(
    page: pymupdf.Page,
    layout: PageLayout,
    target_rect: pymupdf.Rect,
    ocr_lines: list[dict] | None = None,
    sample_style_fn=None,
) -> tuple[float | None, FontWeight | None]:
    """Infer consistent font size and weight from sibling cells in the same column.

    Prevents adjacent numeric cells in the same column from randomly flipping
    between Regular and Bold or jumping to inconsistent point sizes.
    """
    cx = (target_rect.x0 + target_rect.x1) / 2.0
    col_x0, col_x1 = target_rect.x0 - 8.0, target_rect.x1 + 8.0
    for tbl in layout.tables:
        for col in tbl.columns:
            if col.x0 <= cx <= col.x1:
                col_x0, col_x1 = col.x0, col.x1
                break

    siblings: list[pymupdf.Rect] = []
    if ocr_lines:
        for ln in ocr_lines:
            lr = ln.get("rect")
            if not lr or len(lr) != 4:
                continue
            r = pymupdf.Rect([float(v) for v in lr])
            mx = (r.x0 + r.x1) / 2.0
            if col_x0 <= mx <= col_x1 and 4.0 <= r.height <= 42.0:
                siblings.append(r)

    if not siblings:
        siblings = [target_rect]

    heights = [max(4.0, r.height) for r in siblings]
    med_h = float(median(heights))
    consistent_size = round(min(36.0, max(6.0, med_h * 0.84)), 1)

    consistent_weight: FontWeight | None = None
    if sample_style_fn is not None:
        bold_votes = 0
        total_votes = 0
        for sib in siblings[:12]:
            _, _, is_bold = sample_style_fn(page, sib)
            total_votes += 1
            if is_bold:
                bold_votes += 1
        if total_votes > 0:
            consistent_weight = "bold" if bold_votes > total_votes / 2.0 else "regular"

    return consistent_size, consistent_weight
