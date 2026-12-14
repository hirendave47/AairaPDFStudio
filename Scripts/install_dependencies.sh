#!/usr/bin/env bash
# Aaira PDF Studio – dependency installer
# Creates a dedicated virtual environment for the PDF engine and installs the
# Python packages it needs. Nothing is installed into the system Python.
set -euo pipefail

APP_SUPPORT="$HOME/Library/Application Support/AIPDFEditor"
VENV="$APP_SUPPORT/python-env"
REQUIREMENTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../Resources/Python/requirements.txt"

echo "Aaira PDF Studio dependency setup"
echo "---------------------------------"

if ! command -v brew >/dev/null 2>&1; then
    echo "Homebrew is required. Install it from https://brew.sh and re-run this script."
    exit 1
fi

echo "==> Installing command-line tools (Poppler, QPDF, Tesseract, Ghostscript)"
brew install python poppler qpdf tesseract ghostscript

echo "==> Creating virtual environment at: $VENV"
mkdir -p "$APP_SUPPORT"
"$(brew --prefix)/bin/python3" -m venv "$VENV"

echo "==> Upgrading pip"
"$VENV/bin/python" -m pip install --upgrade pip

echo "==> Installing Python packages"
if [[ -f "$REQUIREMENTS" ]]; then
    "$VENV/bin/python" -m pip install -r "$REQUIREMENTS"
else
    "$VENV/bin/python" -m pip install \
        pymupdf pillow numpy pikepdf pypdf pdfplumber reportlab \
        pydantic jsonschema num2words fonttools pytest
fi

echo
echo "Optional advanced tools:"
echo "  brew install ocrmypdf imagemagick mupdf-tools"
echo
echo "Verifying installation…"
"$VENV/bin/python" - <<'PY'
import pymupdf, pikepdf, pdfplumber, pypdf, reportlab, numpy, PIL, pydantic
print("PyMuPDF", pymupdf.__version__)
print("pikepdf", pikepdf.__version__)
print("PDF engine packages OK")
PY

echo
echo "Done. Aaira PDF Studio will detect the environment automatically."
