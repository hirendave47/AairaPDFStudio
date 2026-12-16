"""Independent document layout, style, table, and protection data models.

OCR results describe recognized text only; they must never be treated directly
as unconstrained layout containers. Layout containers, paragraphs, sections,
tables, text styles, and protected regions live here separately.
"""

from __future__ import annotations

from dataclasses import asdict, dataclass, field
from typing import Literal

FontWeight = Literal["regular", "medium", "semibold", "bold"]
TextAlignment = Literal["left", "center", "right", "justify"]
ContainerKind = Literal[
    "page_body",
    "header",
    "footer",
    "paragraph",
    "section",
    "table",
    "table_cell",
    "annotation",
    "protected",
]
ProtectedKind = Literal[
    "cryptographic_signature",
    "visual_signature",
    "stamp",
    "seal",
]


@dataclass(frozen=True)
class RecognizedText:
    """Raw OCR output describing recognized content (never a layout container)."""

    page: int
    text: str
    rect: tuple[float, float, float, float]
    confidence: float = 0.0
    engine: str = "vision"

    def to_dict(self) -> dict:
        return {
            "page": self.page,
            "text": self.text,
            "rect": [round(v, 2) for v in self.rect],
            "confidence": round(self.confidence, 3),
            "engine": self.engine,
        }


@dataclass(frozen=True)
class TextStyle:
    """Named reusable typography style."""

    name: str
    font_family: str = "sans"
    weight: FontWeight = "regular"
    italic: bool = False
    font_size: float = 10.0
    line_height: float = 13.5
    paragraph_spacing: float = 6.0
    alignment: TextAlignment = "left"
    color: tuple[float, float, float] = (0.0, 0.0, 0.0)

    def to_dict(self) -> dict:
        return {
            "name": self.name,
            "font_family": self.font_family,
            "weight": self.weight,
            "italic": self.italic,
            "font_size": round(self.font_size, 2),
            "line_height": round(self.line_height, 2),
            "paragraph_spacing": round(self.paragraph_spacing, 2),
            "alignment": self.alignment,
            "color": [round(c, 3) for c in self.color],
        }


NAMED_TEXT_STYLES: dict[str, TextStyle] = {
    "draft_banner": TextStyle(
        name="draft_banner",
        font_family="sans",
        weight="bold",
        font_size=9.5,
        line_height=13.0,
        paragraph_spacing=4.0,
        alignment="left",
        color=(0.55, 0.1, 0.1),
    ),
    "title": TextStyle(
        name="title",
        font_family="sans",
        weight="bold",
        font_size=18.0,
        line_height=22.0,
        paragraph_spacing=6.0,
        alignment="left",
        color=(0.07, 0.09, 0.13),
    ),
    "subtitle": TextStyle(
        name="subtitle",
        font_family="sans",
        weight="medium",
        italic=True,
        font_size=10.5,
        line_height=14.0,
        paragraph_spacing=6.0,
        alignment="left",
        color=(0.3, 0.34, 0.4),
    ),
    "heading": TextStyle(
        name="heading",
        font_family="sans",
        weight="semibold",
        font_size=11.5,
        line_height=15.0,
        paragraph_spacing=5.0,
        alignment="left",
        color=(0.07, 0.09, 0.13),
    ),
    "body": TextStyle(
        name="body",
        font_family="sans",
        weight="regular",
        font_size=9.5,
        line_height=13.5,
        paragraph_spacing=6.0,
        alignment="left",
        color=(0.12, 0.14, 0.18),
    ),
    "table_header": TextStyle(
        name="table_header",
        font_family="sans",
        weight="bold",
        font_size=8.5,
        line_height=11.5,
        paragraph_spacing=2.0,
        alignment="left",
        color=(1.0, 1.0, 1.0),
    ),
    "table_cell": TextStyle(
        name="table_cell",
        font_family="sans",
        weight="regular",
        font_size=8.5,
        line_height=11.5,
        paragraph_spacing=2.0,
        alignment="left",
        color=(0.1, 0.12, 0.15),
    ),
    "table_numeric": TextStyle(
        name="table_numeric",
        font_family="sans",
        weight="regular",
        font_size=8.5,
        line_height=11.5,
        paragraph_spacing=2.0,
        alignment="right",
        color=(0.1, 0.12, 0.15),
    ),
    "table_total": TextStyle(
        name="table_total",
        font_family="sans",
        weight="bold",
        font_size=9.0,
        line_height=12.0,
        paragraph_spacing=2.0,
        alignment="right",
        color=(0.05, 0.07, 0.1),
    ),
    "caption": TextStyle(
        name="caption",
        font_family="sans",
        weight="regular",
        font_size=8.0,
        line_height=11.0,
        paragraph_spacing=3.0,
        alignment="left",
        color=(0.35, 0.38, 0.43),
    ),
    "footer": TextStyle(
        name="footer",
        font_family="sans",
        weight="regular",
        font_size=8.5,
        line_height=11.0,
        paragraph_spacing=2.0,
        alignment="center",
        color=(0.3, 0.3, 0.3),
    ),
}


@dataclass(frozen=True)
class LayoutPadding:
    top: float = 1.5
    right: float = 2.0
    bottom: float = 1.5
    left: float = 2.0

    def to_dict(self) -> dict:
        return {
            "top": round(self.top, 2),
            "right": round(self.right, 2),
            "bottom": round(self.bottom, 2),
            "left": round(self.left, 2),
        }


@dataclass
class LayoutContainer:
    """Explicit permitted layout region for generated or edited text."""

    id: str
    kind: ContainerKind
    page: int
    bounds: tuple[float, float, float, float]
    padding: LayoutPadding = field(default_factory=LayoutPadding)
    style_name: str | None = None
    single_line: bool = False
    clip_safe: bool = True

    @property
    def inner_bounds(self) -> tuple[float, float, float, float]:
        x0 = self.bounds[0] + self.padding.left
        y0 = self.bounds[1] + self.padding.top
        x1 = self.bounds[2] - self.padding.right
        y1 = self.bounds[3] - self.padding.bottom
        if x1 <= x0:
            x0, x1 = self.bounds[0], self.bounds[2]
        if y1 <= y0:
            y0, y1 = self.bounds[1], self.bounds[3]
        return (x0, y0, x1, y1)

    @property
    def inner_width(self) -> float:
        ib = self.inner_bounds
        return max(0.0, ib[2] - ib[0])

    @property
    def inner_height(self) -> float:
        ib = self.inner_bounds
        return max(0.0, ib[3] - ib[1])

    def to_dict(self) -> dict:
        return {
            "id": self.id,
            "kind": self.kind,
            "page": self.page,
            "bounds": [round(v, 2) for v in self.bounds],
            "padding": self.padding.to_dict(),
            "style_name": self.style_name,
            "single_line": self.single_line,
            "clip_safe": self.clip_safe,
        }


@dataclass
class ParagraphBlock:
    id: str
    page: int
    bounds: tuple[float, float, float, float]
    text: str
    style_name: str = "body"
    line_count: int = 1

    def to_dict(self) -> dict:
        return {
            "id": self.id,
            "page": self.page,
            "bounds": [round(v, 2) for v in self.bounds],
            "text": self.text,
            "style_name": self.style_name,
            "line_count": self.line_count,
        }


@dataclass
class DocumentSection:
    id: str
    title: str
    page: int
    bounds: tuple[float, float, float, float]
    paragraph_ids: list[str] = field(default_factory=list)
    table_ids: list[str] = field(default_factory=list)

    def to_dict(self) -> dict:
        return {
            "id": self.id,
            "title": self.title,
            "page": self.page,
            "bounds": [round(v, 2) for v in self.bounds],
            "paragraph_ids": list(self.paragraph_ids),
            "table_ids": list(self.table_ids),
        }


@dataclass
class TableColumnSpec:
    index: int
    x0: float
    x1: float
    alignment: TextAlignment = "left"
    is_numeric: bool = False
    style_name: str = "table_cell"
    inferred_font_size: float | None = None
    inferred_weight: FontWeight | None = None

    @property
    def width(self) -> float:
        return max(0.0, self.x1 - self.x0)

    def to_dict(self) -> dict:
        return {
            "index": self.index,
            "x0": round(self.x0, 2),
            "x1": round(self.x1, 2),
            "width": round(self.width, 2),
            "alignment": self.alignment,
            "is_numeric": self.is_numeric,
            "style_name": self.style_name,
            "inferred_font_size": self.inferred_font_size,
            "inferred_weight": self.inferred_weight,
        }


@dataclass
class TableRowSpec:
    index: int
    y0: float
    y1: float
    is_header: bool = False
    is_summary: bool = False

    @property
    def height(self) -> float:
        return max(0.0, self.y1 - self.y0)

    def to_dict(self) -> dict:
        return {
            "index": self.index,
            "y0": round(self.y0, 2),
            "y1": round(self.y1, 2),
            "height": round(self.height, 2),
            "is_header": self.is_header,
            "is_summary": self.is_summary,
        }


@dataclass
class TableCellSpec:
    row: int
    col: int
    bounds: tuple[float, float, float, float]
    text: str = ""
    alignment: TextAlignment = "left"
    style_name: str = "table_cell"
    padding: LayoutPadding = field(default_factory=lambda: LayoutPadding(1.5, 2.5, 1.5, 2.5))

    def to_container(self, table_id: str, page: int, single_line: bool = False) -> LayoutContainer:
        return LayoutContainer(
            id=f"{table_id}-r{self.row}-c{self.col}",
            kind="table_cell",
            page=page,
            bounds=self.bounds,
            padding=self.padding,
            style_name=self.style_name,
            single_line=single_line,
            clip_safe=True,
        )

    def to_dict(self) -> dict:
        return {
            "row": self.row,
            "col": self.col,
            "bounds": [round(v, 2) for v in self.bounds],
            "text": self.text,
            "alignment": self.alignment,
            "style_name": self.style_name,
            "padding": self.padding.to_dict(),
        }


@dataclass
class DocumentTable:
    id: str
    page: int
    bounds: tuple[float, float, float, float]
    columns: list[TableColumnSpec] = field(default_factory=list)
    rows: list[TableRowSpec] = field(default_factory=list)
    cells: list[TableCellSpec] = field(default_factory=list)
    has_borders: bool = True
    vertical_rules: list[float] = field(default_factory=list)
    horizontal_rules: list[float] = field(default_factory=list)
    source: str = "deterministic"

    def to_dict(self) -> dict:
        return {
            "id": self.id,
            "page": self.page,
            "bounds": [round(v, 2) for v in self.bounds],
            "columns": [c.to_dict() for c in self.columns],
            "rows": [r.to_dict() for r in self.rows],
            "cells": [cell.to_dict() for cell in self.cells],
            "has_borders": self.has_borders,
            "vertical_rules": [round(v, 2) for v in self.vertical_rules],
            "horizontal_rules": [round(v, 2) for v in self.horizontal_rules],
            "source": self.source,
        }


@dataclass
class ProtectedRegion:
    """Signature, seal, or authorization region that must never be copied/misrepresented."""

    id: str
    page: int
    kind: ProtectedKind
    bounds: tuple[float, float, float, float]
    reason: str
    immutable: bool = True

    def to_dict(self) -> dict:
        return {
            "id": self.id,
            "page": self.page,
            "kind": self.kind,
            "bounds": [round(v, 2) for v in self.bounds],
            "reason": self.reason,
            "immutable": self.immutable,
        }


@dataclass
class PageLayout:
    page: int
    width: float
    height: float
    containers: list[LayoutContainer] = field(default_factory=list)
    paragraphs: list[ParagraphBlock] = field(default_factory=list)
    sections: list[DocumentSection] = field(default_factory=list)
    tables: list[DocumentTable] = field(default_factory=list)
    protected_regions: list[ProtectedRegion] = field(default_factory=list)
    vertical_rules: list[float] = field(default_factory=list)
    horizontal_rules: list[float] = field(default_factory=list)

    def to_dict(self) -> dict:
        return {
            "page": self.page,
            "width": round(self.width, 2),
            "height": round(self.height, 2),
            "containers": [c.to_dict() for c in self.containers],
            "paragraphs": [p.to_dict() for p in self.paragraphs],
            "sections": [s.to_dict() for s in self.sections],
            "tables": [t.to_dict() for t in self.tables],
            "protected_regions": [r.to_dict() for r in self.protected_regions],
            "vertical_rules": [round(v, 2) for v in self.vertical_rules],
            "horizontal_rules": [round(v, 2) for v in self.horizontal_rules],
        }
