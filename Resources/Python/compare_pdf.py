"""Visual comparison between the original and the modified document."""

from __future__ import annotations

import os
from collections import deque
from pathlib import Path

import numpy as np
import pymupdf

try:  # optional dependency
    from PIL import Image
except Exception:  # pragma: no cover
    Image = None

try:  # optional dependency (AGENTS.md §3, §21)
    from skimage.metrics import structural_similarity as _ssim_fn
except Exception:  # pragma: no cover
    _ssim_fn = None

try:  # optional dependency for fast Gaussian SSIM fallback
    import cv2 as _cv2
except Exception:  # pragma: no cover
    _cv2 = None


def _page_array(page: pymupdf.Page, dpi: int) -> np.ndarray:
    pix = page.get_pixmap(dpi=dpi, colorspace=pymupdf.csRGB, alpha=False)
    array = np.frombuffer(pix.samples, dtype=np.uint8).reshape(pix.height, pix.width, pix.n)
    return array[:, :, :3]


def _diff_regions(diff: np.ndarray, threshold: int = 24, tile: int = 16,
                  min_pixels: int = 20, max_regions: int = 32) -> list[dict]:
    """Group changed pixels into distinct connected tile regions."""
    mask = diff > threshold
    if not mask.any():
        return []
    height, width = mask.shape
    rows = (height + tile - 1) // tile
    cols = (width + tile - 1) // tile
    grid = np.zeros((rows, cols), dtype=bool)
    for r in range(rows):
        y0, y1 = r * tile, min(height, (r + 1) * tile)
        row_slice = mask[y0:y1]
        if not row_slice.any():
            continue
        for c in range(cols):
            x0, x1 = c * tile, min(width, (c + 1) * tile)
            if row_slice[:, x0:x1].any():
                grid[r, c] = True

    visited = np.zeros_like(grid)
    regions: list[dict] = []
    for r in range(rows):
        for c in range(cols):
            if not grid[r, c] or visited[r, c]:
                continue
            queue = deque([(r, c)])
            visited[r, c] = True
            min_r = max_r = r
            min_c = max_c = c
            while queue:
                cr, cc = queue.popleft()
                min_r, max_r = min(min_r, cr), max(max_r, cr)
                min_c, max_c = min(min_c, cc), max(max_c, cc)
                for dr in (-1, 0, 1):
                    for dc in (-1, 0, 1):
                        nr, nc = cr + dr, cc + dc
                        if 0 <= nr < rows and 0 <= nc < cols and grid[nr, nc] and not visited[nr, nc]:
                            visited[nr, nc] = True
                            queue.append((nr, nc))
            by0, by1 = min_r * tile, min(height, (max_r + 1) * tile)
            bx0, bx1 = min_c * tile, min(width, (max_c + 1) * tile)
            sub = mask[by0:by1, bx0:bx1]
            pixels = int(sub.sum())
            if pixels < min_pixels:
                continue
            ys, xs = np.where(sub)
            regions.append({
                "x0": int(bx0 + xs[0]),
                "y0": int(by0 + ys[0]),
                "x1": int(bx0 + xs[-1]),
                "y1": int(by0 + ys[-1]),
                "pixels": pixels,
            })

    regions.sort(key=lambda item: item["pixels"], reverse=True)
    return regions[:max_regions]


def _ssim_backend() -> str | None:
    """Return the active SSIM computation backend."""
    if _ssim_fn is not None:
        return "skimage"
    if _cv2 is not None and np is not None:
        return "opencv_numpy"
    if np is not None:
        return "numpy"
    return None


def _gaussian_filter_2d(image: np.ndarray, size: int = 11, sigma: float = 1.5) -> np.ndarray:
    """Compute a 2D Gaussian blur using OpenCV when available, else separable NumPy."""
    if _cv2 is not None:
        return _cv2.GaussianBlur(image, (size, size), sigmaX=sigma, sigmaY=sigma, borderType=_cv2.BORDER_REFLECT)
    radius = size // 2
    coords = np.arange(-radius, radius + 1, dtype=np.float64)
    kernel = np.exp(-(coords ** 2) / (2.0 * sigma ** 2))
    kernel /= kernel.sum()
    padded_h = np.pad(image, ((0, 0), (radius, radius)), mode="reflect")
    horiz = np.apply_along_axis(lambda row: np.convolve(row, kernel, mode="valid"), 1, padded_h)
    padded_v = np.pad(horiz, ((radius, radius), (0, 0)), mode="reflect")
    return np.apply_along_axis(lambda col: np.convolve(col, kernel, mode="valid"), 0, padded_v)


def _fallback_ssim(gray_a: np.ndarray, gray_b: np.ndarray) -> float:
    """Wang et al. (2004) SSIM over an 11x11 Gaussian window without scikit-image."""
    c1 = (0.01 * 255.0) ** 2
    c2 = (0.03 * 255.0) ** 2
    mu_a = _gaussian_filter_2d(gray_a)
    mu_b = _gaussian_filter_2d(gray_b)
    mu_a2 = mu_a * mu_a
    mu_b2 = mu_b * mu_b
    mu_ab = mu_a * mu_b

    sigma_a2 = np.maximum(_gaussian_filter_2d(gray_a * gray_a) - mu_a2, 0.0)
    sigma_b2 = np.maximum(_gaussian_filter_2d(gray_b * gray_b) - mu_b2, 0.0)
    sigma_ab = _gaussian_filter_2d(gray_a * gray_b) - mu_ab

    num = (2.0 * mu_ab + c1) * (2.0 * sigma_ab + c2)
    den = (mu_a2 + mu_b2 + c1) * (sigma_a2 + sigma_b2 + c2)
    ssim_map = num / den
    # Crop 5-pixel border to match skimage's valid-window averaging
    if ssim_map.shape[0] > 10 and ssim_map.shape[1] > 10:
        ssim_map = ssim_map[5:-5, 5:-5]
    return float(np.mean(ssim_map))


def _compute_ssim(a: np.ndarray, b: np.ndarray) -> float | None:
    if np is None or min(a.shape[0], a.shape[1]) < 11:
        return None
    try:
        gray_a = np.dot(a[..., :3], [0.299, 0.587, 0.114]).astype(np.float64)
        gray_b = np.dot(b[..., :3], [0.299, 0.587, 0.114]).astype(np.float64)
        if _ssim_fn is not None:
            score = float(_ssim_fn(gray_a, gray_b, data_range=255.0))
        else:
            score = _fallback_ssim(gray_a, gray_b)
        return round(score, 5)
    except Exception:
        return None


def compare_documents(original: str | Path, modified: str | Path, dpi: int = 100,
                      preview_dir: str | None = None) -> dict:
    left = pymupdf.open(str(original))
    right = pymupdf.open(str(modified))
    try:
        left_count, right_count = left.page_count, right.page_count
        page_count = max(left_count, right_count)
        pages = []

        for index in range(page_count):
            entry: dict = {"page": index + 1}
            if index >= left_count or index >= right_count:
                entry.update({"changed": True, "reason": "page added or removed",
                              "difference_ratio": 1.0, "difference_percent": 100.0})
                pages.append(entry)
                continue
            a = _page_array(left[index], dpi)
            b = _page_array(right[index], dpi)
            size_changed = a.shape != b.shape
            if size_changed:
                height = min(a.shape[0], b.shape[0])
                width = min(a.shape[1], b.shape[1])
                a = a[:height, :width]
                b = b[:height, :width]
            diff = np.abs(a.astype(np.int16) - b.astype(np.int16)).max(axis=2)
            changed_pixels = int((diff > 24).sum())
            total_pixels = int(diff.size) or 1
            ratio = changed_pixels / total_pixels
            regions = _diff_regions(diff)
            changed = size_changed or ratio > 0.00005
            ssim_backend = _ssim_backend()
            ssim_score = _compute_ssim(a, b) if changed else (1.0 if ssim_backend is not None else None)
            entry.update({
                "changed": changed,
                "difference_ratio": round(float(ratio), 6),
                "difference_percent": round(float(ratio) * 100, 3),
                "changed_pixels": changed_pixels,
                "page_width_px": int(a.shape[1]),
                "page_height_px": int(a.shape[0]),
                "regions": regions,
            })
            if size_changed:
                entry["reason"] = "page dimensions changed"
            if ssim_score is not None:
                entry["ssim"] = ssim_score
            if preview_dir and changed and Image is not None:
                os.makedirs(preview_dir, exist_ok=True)
                overlay = b.copy()
                # Blend a bright crimson tint over changed pixels against the modified render.
                mask = diff > 24
                overlay[mask] = (
                    (overlay[mask].astype(np.uint16) * 1 + np.array([255, 45, 45], dtype=np.uint16) * 2) // 3
                ).astype(np.uint8)
                path = os.path.join(preview_dir, f"diff-page-{index + 1:03d}.png")
                Image.fromarray(overlay).save(path)
                entry["diff_preview"] = path
            pages.append(entry)
    finally:
        left.close()
        right.close()

    changed_pages = [p["page"] for p in pages if p.get("changed")]
    ssim_values = [p["ssim"] for p in pages if "ssim" in p]
    return {
        "page_count_original": left_count,
        "page_count_modified": right_count,
        "changed_pages": changed_pages,
        "unchanged_pages": [p for p in range(1, page_count + 1) if p not in changed_pages],
        "ssim_available": _ssim_backend() is not None,
        "ssim_backend": _ssim_backend(),
        "pages": pages,
        "summary": {
            "changed_page_count": len(changed_pages),
            "max_difference_percent": max((p.get("difference_percent", 0) for p in pages), default=0),
            "min_ssim": min(ssim_values) if ssim_values else None,
        },
    }


def render_pages(path: str | Path, pages_spec=None, dpi: int = 110,
                 output_dir: str | None = None) -> dict:
    from common import resolve_pages

    doc = pymupdf.open(str(path))
    try:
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
        return {"pages": outputs}
    finally:
        doc.close()
