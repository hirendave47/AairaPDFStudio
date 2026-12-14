"""Visual comparison between the original and the modified document."""

from __future__ import annotations

import os

import numpy as np
import pymupdf

try:  # optional dependency
    from PIL import Image
except Exception:  # pragma: no cover
    Image = None


def _page_array(page: pymupdf.Page, dpi: int) -> np.ndarray:
    pix = page.get_pixmap(dpi=dpi, colorspace=pymupdf.csRGB, alpha=False)
    array = np.frombuffer(pix.samples, dtype=np.uint8).reshape(pix.height, pix.width, pix.n)
    return array[:, :, :3]


def _diff_regions(diff: np.ndarray, min_area: int = 400) -> list[dict]:
    """Return coarse bounding boxes of changed areas in pixel coordinates."""
    mask = diff > 24
    if not mask.any():
        return []
    rows = np.where(mask.any(axis=1))[0]
    cols = np.where(mask.any(axis=0))[0]
    regions = [{
        "x0": int(cols[0]), "y0": int(rows[0]),
        "x1": int(cols[-1]), "y1": int(rows[-1]),
        "pixels": int(mask.sum()),
    }]
    return [r for r in regions if r["pixels"] >= min_area]


def compare_documents(original: str, modified: str, dpi: int = 100,
                      preview_dir: str | None = None) -> dict:
    left = pymupdf.open(original)
    right = pymupdf.open(modified)
    left_count, right_count = left.page_count, right.page_count
    page_count = max(left_count, right_count)
    pages = []

    for index in range(page_count):
        entry = {"page": index + 1}
        if index >= left.page_count or index >= right.page_count:
            entry.update({"changed": True, "reason": "page added or removed",
                          "difference_ratio": 1.0})
            pages.append(entry)
            continue
        a = _page_array(left[index], dpi)
        b = _page_array(right[index], dpi)
        if a.shape != b.shape:
            height = min(a.shape[0], b.shape[0])
            width = min(a.shape[1], b.shape[1])
            a = a[:height, :width]
            b = b[:height, :width]
        diff = np.abs(a.astype(np.int16) - b.astype(np.int16)).max(axis=2)
        changed_pixels = int((diff > 24).sum())
        total_pixels = int(diff.size) or 1
        ratio = changed_pixels / total_pixels
        regions = _diff_regions(diff)
        entry.update({
            "changed": ratio > 0.00005,
            "difference_ratio": round(float(ratio), 6),
            "difference_percent": round(float(ratio) * 100, 3),
            "changed_pixels": changed_pixels,
            "regions": regions,
        })
        if preview_dir and entry["changed"]:
            os.makedirs(preview_dir, exist_ok=True)
            if Image is not None:
                overlay = a.copy()
                overlay[diff > 24] = (255, 60, 60)
                path = os.path.join(preview_dir, f"diff-page-{index + 1:03d}.png")
                Image.fromarray(overlay).save(path)
                entry["diff_preview"] = path
        pages.append(entry)

    left.close()
    right.close()
    changed_pages = [p["page"] for p in pages if p.get("changed")]
    return {
        "page_count_original": left_count,
        "page_count_modified": right_count,
        "changed_pages": changed_pages,
        "unchanged_pages": [p for p in range(1, page_count + 1) if p not in changed_pages],
        "pages": pages,
        "summary": {
            "changed_page_count": len(changed_pages),
            "max_difference_percent": max((p.get("difference_percent", 0) for p in pages),
                                          default=0),
        },
    }


def render_pages(path: str, pages_spec=None, dpi: int = 110, output_dir: str | None = None) -> dict:
    from common import resolve_pages

    doc = pymupdf.open(path)
    selection = resolve_pages(pages_spec, doc.page_count)
    outputs = []
    for number in selection:
        page = doc[number - 1]
        pix = page.get_pixmap(dpi=dpi)
        entry = {"page": number, "width": pix.width, "height": pix.height}
        if output_dir:
            os.makedirs(output_dir, exist_ok=True)
            target = os.path.join(output_dir, f"page-{number:03d}.png")
            pix.save(target)
            entry["path"] = target
        outputs.append(entry)
    doc.close()
    return {"pages": outputs}
