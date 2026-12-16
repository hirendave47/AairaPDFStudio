"""Tests for dependency detection, optional package handling, and SSIM fallbacks."""

from __future__ import annotations

import builtins
import subprocess
from pathlib import Path

import pymupdf

import compare_pdf
import main as engine_main


def _make_modified_pdf(src: Path, dst: Path) -> None:
    doc = pymupdf.open(str(src))
    page = doc[0]
    hits = page.search_for("UNSIGNED CORRECTED DRAFT")
    assert hits, "fixture must contain the stamp"
    page.add_redact_annot(hits[0], fill=(1, 1, 1))
    page.apply_redactions()
    doc.save(str(dst))
    doc.close()


def test_compare_falls_back_to_opencv_or_numpy_when_skimage_missing(text_pdf, tmp_path, monkeypatch):
    modified = tmp_path / "modified.pdf"
    _make_modified_pdf(text_pdf, modified)

    monkeypatch.setattr(compare_pdf, "_ssim_fn", None)
    result = compare_pdf.compare_documents(str(text_pdf), str(modified), dpi=60)

    assert result["ssim_available"] is True
    assert result["ssim_backend"] in ("opencv_numpy", "numpy")
    assert result["changed_pages"] == [1]
    assert result["pages"][0]["ssim"] < 1.0
    assert result["pages"][1]["ssim"] == 1.0


def test_compare_falls_back_to_pure_numpy_when_skimage_and_cv2_missing(text_pdf, tmp_path, monkeypatch):
    modified = tmp_path / "modified.pdf"
    _make_modified_pdf(text_pdf, modified)

    monkeypatch.setattr(compare_pdf, "_ssim_fn", None)
    monkeypatch.setattr(compare_pdf, "_cv2", None)
    result = compare_pdf.compare_documents(str(text_pdf), str(modified), dpi=60)

    assert result["ssim_available"] is True
    assert result["ssim_backend"] == "numpy"
    assert result["changed_pages"] == [1]
    assert 0.0 <= result["pages"][0]["ssim"] < 1.0
    assert result["pages"][1]["ssim"] == 1.0


def test_doctor_degrades_gracefully_when_optional_packages_missing(monkeypatch):
    real_import = builtins.__import__

    def fake_import(name, globals=None, locals=None, fromlist=(), level=0):
        if name in ("skimage", "cv2", "pytesseract"):
            raise ImportError(f"Simulated missing optional package: {name}")
        return real_import(name, globals, locals, fromlist, level)

    monkeypatch.setattr(builtins, "__import__", fake_import)
    report = engine_main._doctor()

    assert report["python"]
    assert report["packages"]["pymupdf"] is not None
    assert report["packages"]["skimage"] is None
    assert report["packages"]["cv2"] is None
    assert report["packages"]["pytesseract"] is None


def test_install_script_help_exposes_version_and_recreate_flags():
    repo_root = Path(__file__).resolve().parents[3]
    script = repo_root / "Scripts" / "install_dependencies.sh"
    proc = subprocess.run(["bash", str(script), "--help"], capture_output=True, text=True, check=False)
    assert proc.returncode == 0
    assert "--recreate-venv" in proc.stdout
    assert "--python" in proc.stdout
