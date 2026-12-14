#!/usr/bin/env bash
# Verify every dependency Aaira PDF Studio expects and print a report.
set -uo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

FAILED=0
check_tool() {
    local name="$1" required="$2" hint="$3"
    if command -v "$name" >/dev/null 2>&1; then
        printf "  ✓ %-12s %s\n" "$name" "$(command -v "$name")"
    elif [[ "$required" == "required" ]]; then
        printf "  ✗ %-12s missing — %s\n" "$name" "$hint"
        FAILED=1
    else
        printf "  ○ %-12s optional — %s\n" "$name" "$hint"
    fi
}

echo "Command-line tools"
check_tool qpdf required "brew install qpdf"
check_tool pdfinfo required "brew install poppler"
check_tool pdftotext required "brew install poppler"
check_tool pdfimages optional "brew install poppler"
check_tool pdffonts optional "brew install poppler"
check_tool pdftoppm optional "brew install poppler"
check_tool pdftocairo optional "brew install poppler"
check_tool pdfsig optional "brew install poppler"
check_tool tesseract required "brew install tesseract"
check_tool gs optional "brew install ghostscript"
check_tool ocrmypdf optional "brew install ocrmypdf"
check_tool mutool optional "brew install mupdf-tools"
check_tool magick optional "brew install imagemagick"

echo
echo "Python environment"
PRIMARY_VENV="$HOME/Library/Application Support/AairaPDFStudio/python-env"
LEGACY_VENV="$HOME/Library/Application Support/AIPDFEditor/python-env"
VENV=""
if [[ -x "$PRIMARY_VENV/bin/python" ]]; then
    VENV="$PRIMARY_VENV"
    echo "  Using primary venv: $VENV"
elif [[ -x "$LEGACY_VENV/bin/python" ]]; then
    VENV="$LEGACY_VENV"
    echo "  Using legacy fallback venv: $VENV"
    echo "  (Run Scripts/install_dependencies.sh when ready to migrate to AairaPDFStudio.)"
fi

if [[ -n "$VENV" ]]; then
    "$VENV/bin/python" - <<'PY'
import importlib, sys
major, minor = sys.version_info[:2]
print(f"  Python {sys.version.split()[0]}")
failed = False
if (major, minor) < (3, 11):
    print("  ✗ Python 3.11+ is required")
    failed = True
required = ["pymupdf", "pikepdf", "pypdf", "pdfplumber", "reportlab", "numpy", "PIL", "pydantic"]
optional = ["jsonschema", "num2words", "fontTools", "pytest", "cv2", "pytesseract", "skimage"]
for name in required:
    try:
        module = importlib.import_module(name)
        print(f"  ✓ {name:12s} {getattr(module, '__version__', 'installed')}")
    except Exception:
        print(f"  ✗ {name:12s} missing")
        failed = True
for name in optional:
    try:
        module = importlib.import_module(name)
        print(f"  ○ {name:12s} {getattr(module, '__version__', 'installed')}")
    except Exception:
        print(f"  ○ {name:12s} optional, missing")
sys.exit(1 if failed else 0)
PY
    [[ $? -ne 0 ]] && FAILED=1
else
    echo "  ✗ virtual environment missing — run Scripts/install_dependencies.sh"
    FAILED=1
fi

echo
echo "oMLX server"
if curl -fsS --max-time 3 http://127.0.0.1:8000/v1/models >/dev/null 2>&1; then
    echo "  ✓ reachable on http://127.0.0.1:8000"
else
    echo "  ✗ not reachable — start oMLX or adjust the URL in Settings"
    FAILED=1
fi

echo
if [[ $FAILED -eq 0 ]]; then
    echo "All required dependencies are present."
else
    echo "Some required dependencies are missing."
fi
exit $FAILED
