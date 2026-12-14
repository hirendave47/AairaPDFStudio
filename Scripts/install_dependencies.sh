#!/usr/bin/env bash
# Aaira PDF Studio – dependency installer
# Creates a dedicated virtual environment for the PDF engine and installs the
# Python packages it needs. Nothing is installed into the system Python.
#
# Usage: Scripts/install_dependencies.sh [--yes] [--with-optional]
set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

AUTO_YES=0
WITH_OPTIONAL=0
for arg in "$@"; do
    case "$arg" in
        -y|--yes) AUTO_YES=1 ;;
        --with-optional) WITH_OPTIONAL=1 ;;
        -h|--help)
            echo "Usage: $0 [--yes] [--with-optional]"
            echo "  --yes            Skip interactive confirmation prompt"
            echo "  --with-optional  Also install Ghostscript, OCRmyPDF, OpenCV, pytesseract, and scikit-image"
            exit 0
            ;;
        *)
            echo "Unknown option: $arg" >&2
            exit 64
            ;;
    esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_SUPPORT="$HOME/Library/Application Support/AairaPDFStudio"
VENV="$APP_SUPPORT/python-env"
REQUIREMENTS="$SCRIPT_DIR/../Resources/Python/requirements.txt"
OPTIONAL_REQUIREMENTS="$SCRIPT_DIR/../Resources/Python/requirements-optional.txt"

echo "Aaira PDF Studio dependency setup"
echo "---------------------------------"
echo "Required Homebrew packages: python, poppler, qpdf, tesseract"
if [[ $WITH_OPTIONAL -eq 1 ]]; then
    echo "Optional Homebrew packages: ghostscript, ocrmypdf"
fi
echo "Virtual environment path:   $VENV"
echo "Python requirements:        $REQUIREMENTS"
if [[ $WITH_OPTIONAL -eq 1 ]]; then
    echo "Optional Python packages:   $OPTIONAL_REQUIREMENTS"
fi
echo

if [[ $AUTO_YES -eq 0 ]]; then
    read -r -p "Proceed with installation? [y/N] " reply
    if [[ ! "$reply" =~ ^[Yy]$ ]]; then
        echo "Installation cancelled."
        exit 0
    fi
fi

if ! command -v brew >/dev/null 2>&1; then
    echo "Homebrew is required. Install it from https://brew.sh and re-run this script."
    exit 1
fi

echo "==> Installing required command-line tools (Python, Poppler, QPDF, Tesseract)"
brew install python poppler qpdf tesseract

if [[ $WITH_OPTIONAL -eq 1 ]]; then
    echo "==> Installing optional command-line tools (Ghostscript, OCRmyPDF)"
    brew install ghostscript ocrmypdf
fi

echo "==> Creating virtual environment at: $VENV"
mkdir -p "$APP_SUPPORT"
"$(brew --prefix)/bin/python3" -m venv "$VENV"

echo "==> Upgrading pip"
"$VENV/bin/python" -m pip install --upgrade pip

echo "==> Installing required Python packages"
if [[ -f "$REQUIREMENTS" ]]; then
    "$VENV/bin/python" -m pip install -r "$REQUIREMENTS"
else
    "$VENV/bin/python" -m pip install \
        pymupdf pillow numpy pikepdf pypdf pdfplumber reportlab \
        pydantic jsonschema num2words fonttools pytest
fi

if [[ $WITH_OPTIONAL -eq 1 && -f "$OPTIONAL_REQUIREMENTS" ]]; then
    echo "==> Installing optional Python packages (OpenCV, pytesseract, scikit-image)"
    "$VENV/bin/python" -m pip install -r "$OPTIONAL_REQUIREMENTS"
fi

echo
echo "Optional advanced tools (if not already installed):"
echo "  brew install ghostscript ocrmypdf imagemagick mupdf-tools"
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
