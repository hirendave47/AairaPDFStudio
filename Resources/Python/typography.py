"""Deterministic typography engine for PyMuPDF and ReportLab.

Provides:
- Explicit font family + weight resolution (`regular`, `medium`, `semibold`, `bold`, italic).
- macOS system TTF/TTC font extraction via `fontTools` so embedded fonts
  support Unicode currency symbols (`₹`, `€`, `£`, `$`) and consistent weights.
- Exact font metrics (ascender, descender, cap height, line height, text width).
- Automatic per-string glyph coverage checks and font fallback.
- Strict container-bounded fitting (`fit_text_in_container`) that refuses to
  expand out of table cells or silently truncate text.
"""

from __future__ import annotations

import io
import os
import tempfile
from dataclasses import dataclass
from pathlib import Path
from typing import Literal

import pymupdf

from layout_models import FontWeight, LayoutContainer, NAMED_TEXT_STYLES, TextStyle

_FONT_CACHE_DIR = Path(tempfile.gettempdir()) / "aaira-font-cache"

# System font files on macOS ordered by preference.
_MACOS_FONT_CANDIDATES: dict[tuple[str, str, bool], list[tuple[str, int | None]]] = {
    ("sans", "regular", False): [
        ("/System/Library/Fonts/HelveticaNeue.ttc", 0),
        ("/System/Library/Fonts/Helvetica.ttc", 0),
        ("/System/Library/Fonts/Supplemental/Arial.ttf", None),
    ],
    ("sans", "medium", False): [
        ("/System/Library/Fonts/HelveticaNeue.ttc", 10),
        ("/System/Library/Fonts/Avenir Next.ttc", 5),
        ("/System/Library/Fonts/Helvetica.ttc", 0),
    ],
    ("sans", "semibold", False): [
        ("/System/Library/Fonts/Avenir Next.ttc", 2),
        ("/System/Library/Fonts/HelveticaNeue.ttc", 10),
        ("/System/Library/Fonts/HelveticaNeue.ttc", 1),
    ],
    ("sans", "bold", False): [
        ("/System/Library/Fonts/HelveticaNeue.ttc", 1),
        ("/System/Library/Fonts/Helvetica.ttc", 1),
        ("/System/Library/Fonts/Supplemental/Arial Bold.ttf", None),
    ],
    ("sans", "regular", True): [
        ("/System/Library/Fonts/HelveticaNeue.ttc", 2),
        ("/System/Library/Fonts/Helvetica.ttc", 2),
        ("/System/Library/Fonts/Supplemental/Arial Italic.ttf", None),
    ],
    ("sans", "medium", True): [
        ("/System/Library/Fonts/Avenir Next.ttc", 6),
        ("/System/Library/Fonts/HelveticaNeue.ttc", 2),
    ],
    ("sans", "semibold", True): [
        ("/System/Library/Fonts/Avenir Next.ttc", 3),
        ("/System/Library/Fonts/HelveticaNeue.ttc", 3),
    ],
    ("sans", "bold", True): [
        ("/System/Library/Fonts/HelveticaNeue.ttc", 3),
        ("/System/Library/Fonts/Helvetica.ttc", 3),
        ("/System/Library/Fonts/Supplemental/Arial Bold Italic.ttf", None),
    ],
    ("serif", "regular", False): [
        ("/System/Library/Fonts/Supplemental/Times New Roman.ttf", None),
        ("/System/Library/Fonts/Times.ttc", 0),
    ],
    ("serif", "medium", False): [
        ("/System/Library/Fonts/Supplemental/Times New Roman.ttf", None),
        ("/System/Library/Fonts/Times.ttc", 0),
    ],
    ("serif", "semibold", False): [
        ("/System/Library/Fonts/Supplemental/Times New Roman Bold.ttf", None),
        ("/System/Library/Fonts/Times.ttc", 1),
    ],
    ("serif", "bold", False): [
        ("/System/Library/Fonts/Supplemental/Times New Roman Bold.ttf", None),
        ("/System/Library/Fonts/Times.ttc", 1),
    ],
    ("serif", "regular", True): [
        ("/System/Library/Fonts/Supplemental/Times New Roman Italic.ttf", None),
        ("/System/Library/Fonts/Times.ttc", 2),
    ],
    ("serif", "bold", True): [
        ("/System/Library/Fonts/Supplemental/Times New Roman Bold Italic.ttf", None),
        ("/System/Library/Fonts/Times.ttc", 3),
    ],
    ("mono", "regular", False): [
        ("/System/Library/Fonts/SFNSMono.ttf", None),
        ("/System/Library/Fonts/Supplemental/Courier New.ttf", None),
        ("/System/Library/Fonts/Courier.ttc", 0),
    ],
    ("mono", "medium", False): [
        ("/System/Library/Fonts/SFNSMono.ttf", None),
        ("/System/Library/Fonts/Courier.ttc", 0),
    ],
    ("mono", "semibold", False): [
        ("/System/Library/Fonts/Supplemental/Courier New Bold.ttf", None),
        ("/System/Library/Fonts/Courier.ttc", 1),
    ],
    ("mono", "bold", False): [
        ("/System/Library/Fonts/Supplemental/Courier New Bold.ttf", None),
        ("/System/Library/Fonts/Courier.ttc", 1),
    ],
    ("mono", "regular", True): [
        ("/System/Library/Fonts/SFNSMonoItalic.ttf", None),
        ("/System/Library/Fonts/Supplemental/Courier New Italic.ttf", None),
        ("/System/Library/Fonts/Courier.ttc", 2),
    ],
    ("mono", "bold", True): [
        ("/System/Library/Fonts/Supplemental/Courier New Bold Italic.ttf", None),
        ("/System/Library/Fonts/Courier.ttc", 3),
    ],
}

_BASE14_MAP: dict[tuple[str, FontWeight, bool], str] = {
    ("sans", "regular", False): "helv",
    ("sans", "medium", False): "helv",
    ("sans", "semibold", False): "hebo",
    ("sans", "bold", False): "hebo",
    ("sans", "regular", True): "heit",
    ("sans", "medium", True): "heit",
    ("sans", "semibold", True): "hebi",
    ("sans", "bold", True): "hebi",
    ("serif", "regular", False): "tiro",
    ("serif", "medium", False): "tiro",
    ("serif", "semibold", False): "tibo",
    ("serif", "bold", False): "tibo",
    ("serif", "regular", True): "tiit",
    ("serif", "bold", True): "tibi",
    ("mono", "regular", False): "cour",
    ("mono", "medium", False): "cour",
    ("mono", "semibold", False): "cobo",
    ("mono", "bold", False): "cobo",
    ("mono", "regular", True): "coit",
    ("mono", "bold", True): "cobi",
}

_BUFFER_CACHE: dict[tuple[str, int | None], bytes] = {}
_CMAP_CACHE: dict[tuple[str, int | None], set[int]] = {}
_PYMUPDF_FONT_CACHE: dict[str, pymupdf.Font] = {}
_EXTRACTED_TTF_CACHE: dict[tuple[str, int | None], str] = {}


@dataclass(frozen=True)
class ResolvedFont:
    key: str
    family: str
    weight: FontWeight
    italic: bool
    base14: str
    font_path: str | None
    subfont_index: int | None
    font_buffer: bytes | None
    pymupdf_font: pymupdf.Font
    supported_codepoints: set[int] | None

    @property
    def ascender_ratio(self) -> float:
        return float(getattr(self.pymupdf_font, "ascender", 0.88))

    @property
    def descender_ratio(self) -> float:
        return abs(float(getattr(self.pymupdf_font, "descender", -0.22)))

    def text_width(self, text: str, fontsize: float) -> float:
        return float(self.pymupdf_font.text_length(text, fontsize=fontsize))

    def has_all_glyphs(self, text: str) -> list[str]:
        """Return characters in ``text`` missing from this font's cmap."""
        missing: list[str] = []
        for ch in text:
            if ch.isspace():
                continue
            code = ord(ch)
            if self.supported_codepoints is not None:
                if code not in self.supported_codepoints:
                    missing.append(ch)
            else:
                try:
                    if not self.pymupdf_font.has_glyph(code):
                        missing.append(ch)
                except Exception:
                    if code > 255:
                        missing.append(ch)
        return missing


def normalize_family_and_weight(
    font_hint: str | None = None,
    weight_hint: str | None = None,
    italic_hint: bool = False,
) -> tuple[str, FontWeight, bool]:
    """Map legacy Base-14 codes, PDF font names, or hints into canonical family/weight/italic.

    AI-provided arbitrary font names are never executed blindly; they normalize to
    verified deterministic families.
    """
    raw = (font_hint or "").strip().lower()
    weight: FontWeight = "regular"
    italic = bool(italic_hint)
    family = "sans"

    if raw in ("hebo", "tibo", "cobo"):
        weight = "bold"
    elif raw in ("heit", "tiit", "coit"):
        italic = True
    elif raw in ("hebi", "tibi", "cobi"):
        weight = "bold"
        italic = True

    if any(tok in raw for tok in ("times", "serif", "tiro", "tibo", "tiit", "tibi", "georgia", "garamond", "newyork")):
        family = "serif"
    elif any(tok in raw for tok in ("cour", "cobo", "coit", "cobi", "mono", "menlo", "consolas")):
        family = "mono"

    if "semibold" in raw or "demi" in raw:
        weight = "semibold"
    elif "medium" in raw:
        weight = "medium"
    elif any(tok in raw for tok in ("bold", "black", "heavy")):
        weight = "bold"
    if "italic" in raw or "oblique" in raw:
        italic = True

    if weight_hint:
        wh = weight_hint.strip().lower()
        if wh in ("regular", "medium", "semibold", "bold"):
            weight = wh  # type: ignore[assignment]

    return family, weight, italic


def _load_font_buffer_and_cmap(path: str, subfont_index: int | None) -> tuple[bytes | None, set[int] | None]:
    cache_key = (path, subfont_index)
    if cache_key in _BUFFER_CACHE:
        return _BUFFER_CACHE[cache_key], _CMAP_CACHE.get(cache_key)
    try:
        from fontTools.ttLib import TTCollection, TTFont

        if subfont_index is not None and path.lower().endswith(".ttc"):
            ttc = TTCollection(path)
            tt = ttc.fonts[subfont_index]
            buf = io.BytesIO()
            tt.save(buf)
            raw = buf.getvalue()
        else:
            tt = TTFont(path)
            raw = Path(path).read_bytes()
        cmap = tt.getBestCmap() or {}
        codepoints = set(cmap.keys())
        _BUFFER_CACHE[cache_key] = raw
        _CMAP_CACHE[cache_key] = codepoints
        return raw, codepoints
    except Exception:
        return None, None


def _ensure_extracted_ttf(path: str, subfont_index: int | None, key: str) -> str:
    if subfont_index is None and not path.lower().endswith(".ttc"):
        return path
    cache_key = (path, subfont_index)
    cached = _EXTRACTED_TTF_CACHE.get(cache_key)
    if cached and os.path.isfile(cached):
        return cached
    raw, _ = _load_font_buffer_and_cmap(path, subfont_index)
    if raw:
        _FONT_CACHE_DIR.mkdir(parents=True, exist_ok=True)
        out = _FONT_CACHE_DIR / f"{key}.ttf"
        if not out.is_file():
            out.write_bytes(raw)
        _EXTRACTED_TTF_CACHE[cache_key] = str(out)
        return str(out)
    return path


def resolve_font(
    family: str = "sans",
    weight: FontWeight = "regular",
    italic: bool = False,
    text: str = "",
) -> ResolvedFont:
    """Resolve a verified font face with glyph coverage fallback for Unicode text."""
    lookup_key = (family, weight, italic)
    candidates = _MACOS_FONT_CANDIDATES.get(lookup_key) or _MACOS_FONT_CANDIDATES.get((family, weight, False)) or []
    base14 = _BASE14_MAP.get(lookup_key, _BASE14_MAP.get((family, weight, False), "helv"))

    def _build_from_candidate(path: str, sub_idx: int | None, label_suffix: str) -> ResolvedFont | None:
        if not os.path.isfile(path):
            return None
        raw, codepoints = _load_font_buffer_and_cmap(path, sub_idx)
        if raw is None:
            return None
        key = f"aaira_{family}_{weight}_{'it' if italic else 'reg'}_{label_suffix}"
        pm_font = _PYMUPDF_FONT_CACHE.get(key)
        if pm_font is None:
            pm_font = pymupdf.Font(fontbuffer=raw)
            _PYMUPDF_FONT_CACHE[key] = pm_font
        return ResolvedFont(
            key=key,
            family=family,
            weight=weight,
            italic=italic,
            base14=base14,
            font_path=path,
            subfont_index=sub_idx,
            font_buffer=raw,
            pymupdf_font=pm_font,
            supported_codepoints=codepoints,
        )

    primary: ResolvedFont | None = None
    for idx, (path, sub_idx) in enumerate(candidates):
        cand = _build_from_candidate(path, sub_idx, f"c{idx}")
        if cand is not None:
            if primary is None:
                primary = cand
            if not text or not cand.has_all_glyphs(text):
                return cand

    # Unicode fallback (e.g. ₹ or currency symbols missing from serif/mono candidate).
    if text:
        fallback_candidates = [
            ("/System/Library/Fonts/HelveticaNeue.ttc", 1 if weight in ("bold", "semibold") else (10 if weight == "medium" else 0)),
            ("/System/Library/Fonts/Helvetica.ttc", 1 if weight in ("bold", "semibold") else 0),
            ("/System/Library/Fonts/SFNS.ttf", None),
        ]
        for f_idx, (path, sub_idx) in enumerate(fallback_candidates):
            fb = _build_from_candidate(path, sub_idx, f"fb{f_idx}")
            if fb is not None and not fb.has_all_glyphs(text):
                return fb

    if primary is not None:
        return primary

    # Portable Base-14 fallback if no system TTFs are present.
    pm_font = _PYMUPDF_FONT_CACHE.get(base14)
    if pm_font is None:
        pm_font = pymupdf.Font(fontname=base14)
        _PYMUPDF_FONT_CACHE[base14] = pm_font
    return ResolvedFont(
        key=base14,
        family=family,
        weight=weight,
        italic=italic,
        base14=base14,
        font_path=None,
        subfont_index=None,
        font_buffer=None,
        pymupdf_font=pm_font,
        supported_codepoints=None,
    )


def register_reportlab_styles() -> dict[str, str]:
    """Register Unicode-capable macOS fonts with ReportLab and return role -> fontName mapping."""
    from reportlab.pdfbase import pdfmetrics
    from reportlab.pdfbase.ttfonts import TTFont as RLTTFont

    mapping = {
        "regular": "Helvetica",
        "medium": "Helvetica",
        "semibold": "Helvetica-Bold",
        "bold": "Helvetica-Bold",
        "italic": "Helvetica-Oblique",
        "bold_italic": "Helvetica-BoldOblique",
    }
    specs = [
        ("regular", "AairaSansRegular", "sans", "regular", False),
        ("medium", "AairaSansMedium", "sans", "medium", False),
        ("semibold", "AairaSansSemibold", "sans", "semibold", False),
        ("bold", "AairaSansBold", "sans", "bold", False),
        ("italic", "AairaSansItalic", "sans", "regular", True),
        ("bold_italic", "AairaSansBoldItalic", "sans", "bold", True),
    ]
    registered = set(pdfmetrics.getRegisteredFontNames())
    for role, rl_name, fam, wt, ital in specs:
        resolved = resolve_font(family=fam, weight=wt, italic=ital, text="₹€£")
        if not resolved.font_path:
            continue
        if rl_name not in registered:
            try:
                if resolved.subfont_index is not None:
                    pdfmetrics.registerFont(RLTTFont(rl_name, resolved.font_path, subfontIndex=resolved.subfont_index))
                else:
                    ttf_path = _ensure_extracted_ttf(resolved.font_path, resolved.subfont_index, rl_name)
                    pdfmetrics.registerFont(RLTTFont(rl_name, ttf_path))
                registered.add(rl_name)
            except Exception:
                continue
        if rl_name in registered:
            mapping[role] = rl_name
    return mapping


def get_named_style(name: str) -> TextStyle:
    return NAMED_TEXT_STYLES.get(name, NAMED_TEXT_STYLES["body"])


def ensure_page_font(page: pymupdf.Page, font: ResolvedFont) -> str:
    """Embed/register ``font`` on ``page`` if it uses a font buffer, returning fontname."""
    if font.font_buffer is None:
        return font.base14
    try:
        page.insert_font(fontname=font.key, fontbuffer=font.font_buffer)
        return font.key
    except Exception:
        return font.base14


def wrap_lines(text: str, font: ResolvedFont, fontsize: float, max_width: float) -> list[str]:
    """Word-wrap ``text`` deterministically without splitting inside numeric tokens."""
    if not text:
        return []
    out: list[str] = []
    for raw_para in text.splitlines() or [""]:
        words = raw_para.split()
        if not words:
            out.append("")
            continue
        current = words[0]
        for word in words[1:]:
            candidate = f"{current} {word}"
            if font.text_width(candidate, fontsize) <= max_width + 0.25:
                current = candidate
            else:
                out.append(current)
                current = word
        out.append(current)
    return out


@dataclass
class FitResult:
    fits: bool
    font: ResolvedFont
    font_size: float
    box: pymupdf.Rect
    line_count: int
    wrapped: bool
    needed_width: float
    needed_height: float
    missing_glyphs: list[str]
    reason: str | None = None


def fit_text_in_container(
    text: str,
    container: LayoutContainer,
    font: ResolvedFont,
    target_font_size: float,
    align: int = 0,
    allow_shrink: bool = True,
    min_font_size: float = 5.5,
    single_line: bool | None = None,
) -> FitResult:
    """Fit ``text`` strictly inside ``container`` without crossing its boundaries.

    Never expands the textbox outside ``container.bounds`` and never silently
    truncates overflowing text: if it cannot fit cleanly above ``min_font_size``,
    returns ``fits=False`` with a clear diagnostic ``reason``.
    """
    is_single = container.single_line if single_line is None else single_line
    ib = container.inner_bounds
    avail_w = max(1.0, ib[2] - ib[0])
    avail_h = max(1.0, ib[3] - ib[1])
    missing = font.has_all_glyphs(text)

    # Cap initial size vertically so PyMuPDF insert_textbox (which needs ~1.38–1.40 * fontsize
    # for ascender + descender + default line-leading) fits cleanly inside the container height.
    line_factor = max(1.40, font.ascender_ratio + font.descender_ratio + 0.24)
    size = float(target_font_size)
    if is_single and allow_shrink and size * line_factor > avail_h + 0.5:
        size = max(min_font_size, round(avail_h / line_factor, 1))

    def _measure_at(sz: float) -> tuple[bool, int, bool, float, float, str | None]:
        if is_single:
            w = font.text_width(text, sz)
            h = sz * line_factor
            if w > avail_w + 0.25:
                return False, 1, False, w, h, (
                    f"Text width {w:.1f} pt exceeds cell width {avail_w:.1f} pt at {sz:.1f} pt"
                )
            if h > avail_h + 1.5:
                return False, 1, False, w, h, (
                    f"Line height {h:.1f} pt exceeds cell height {avail_h:.1f} pt at {sz:.1f} pt"
                )
            return True, 1, False, w, h, None

        lines = wrap_lines(text, font, sz, avail_w)
        line_h = sz * max(1.22, line_factor)
        max_w = max((font.text_width(ln, sz) for ln in lines), default=0.0)
        total_h = len(lines) * line_h
        if max_w > avail_w + 0.5:
            return False, len(lines), len(lines) > 1, max_w, total_h, (
                f"Unbreakable token width {max_w:.1f} pt exceeds container width {avail_w:.1f} pt"
            )
        if total_h > avail_h + 1.5:
            return False, len(lines), len(lines) > 1, max_w, total_h, (
                f"Wrapped height {total_h:.1f} pt ({len(lines)} lines) exceeds height {avail_h:.1f} pt"
            )
        return True, len(lines), len(lines) > 1, max_w, total_h, None

    ok, n_lines, wrapped, need_w, need_h, reason = _measure_at(size)
    if not ok and allow_shrink:
        # Step down smoothly to find largest readable size that fits inside container.
        candidate = size
        if is_single and need_w > avail_w and need_w > 0:
            candidate = min(candidate, max(min_font_size, round(size * (avail_w / need_w) * 0.97, 1)))
        while candidate >= min_font_size:
            ok2, n_lines2, wrapped2, need_w2, need_h2, reason2 = _measure_at(candidate)
            if ok2:
                size, ok, n_lines, wrapped, need_w, need_h, reason = (
                    candidate, True, n_lines2, wrapped2, need_w2, need_h2, None
                )
                break
            next_cand = round(candidate - 0.5, 1)
            if next_cand == candidate:
                break
            candidate = next_cand

    if missing:
        ok = False
        reason = f"Missing font glyph(s): {', '.join(missing[:6])}"

    # Construct an insert_textbox rectangle strictly inside container.bounds (respecting padding).
    # Note: PyMuPDF's insert_textbox requires rect height >= ~line_factor * fontsize to emit a line,
    # so for tight single-line cells we center vertically inside container.bounds without exceeding
    # container.bounds horizontally or overflowing table row borders.
    box_x0, box_x1 = ib[0], ib[2]
    if is_single:
        min_pm_h = size * (font.ascender_ratio + font.descender_ratio + 0.16)
        cy = (ib[1] + ib[3]) / 2.0
        half_h = max(avail_h / 2.0, min_pm_h / 2.0)
        box_y0 = max(container.bounds[1], cy - half_h)
        box_y1 = min(container.bounds[3], cy + half_h)
        if box_y1 - box_y0 < min_pm_h:
            # Allow minimal vertical slack (<=1.5pt) within cell border stroke only if still within container+1.5pt.
            needed_slack = (min_pm_h - (box_y1 - box_y0)) / 2.0
            if needed_slack <= 1.5:
                box_y0 -= needed_slack
                box_y1 += needed_slack
    else:
        box_y0, box_y1 = ib[1], ib[3]

    return FitResult(
        fits=ok,
        font=font,
        font_size=size,
        box=pymupdf.Rect(box_x0, box_y0, box_x1, box_y1),
        line_count=n_lines,
        wrapped=wrapped,
        needed_width=round(need_w, 2),
        needed_height=round(need_h, 2),
        missing_glyphs=missing,
        reason=reason,
    )
