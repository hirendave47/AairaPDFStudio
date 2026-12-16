#!/usr/bin/env bash
# Aaira PDF Studio – dependency installer
# Creates a dedicated virtual environment for the PDF engine and installs the
# Python packages it needs. Nothing is installed into the system Python.
#
# Usage: Scripts/install_dependencies.sh [--yes] [--with-optional] [--recreate-venv] [--python <formula|path>]
set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

AUTO_YES=0
WITH_OPTIONAL=0
RECREATE_VENV=0
PYTHON_SPEC="${AIRA_PYTHON:-}"

while [[ $# -gt 0 ]]; do
    case "$1" in
        -y|--yes)
            AUTO_YES=1
            shift
            ;;
        --with-optional)
            WITH_OPTIONAL=1
            shift
            ;;
        --recreate-venv)
            RECREATE_VENV=1
            shift
            ;;
        --python)
            if [[ $# -lt 2 ]]; then
                echo "Missing value for --python" >&2
                exit 64
            fi
            PYTHON_SPEC="$2"
            shift 2
            ;;
        --python=*)
            PYTHON_SPEC="${1#*=}"
            shift
            ;;
        -h|--help)
            echo "Usage: $0 [--yes] [--with-optional] [--recreate-venv] [--python <formula|path>]"
            echo "  --yes                  Skip interactive confirmation prompt"
            echo "  --with-optional        Also install Ghostscript, OCRmyPDF, OpenCV, pytesseract, and scikit-image"
            echo "  --recreate-venv        Safely remove and recreate the virtual environment"
            echo "  --python <spec>        Use a specific Homebrew formula (e.g. python@3.14) or Python executable path"
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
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
echo "Required Homebrew packages: poppler, qpdf, tesseract (and Python runtime)"
if [[ $WITH_OPTIONAL -eq 1 ]]; then
    echo "Optional Homebrew packages: ghostscript, ocrmypdf"
fi
echo "Virtual environment path:   $VENV"
echo "Python requirements:        $REQUIREMENTS"
if [[ $WITH_OPTIONAL -eq 1 ]]; then
    echo "Optional Python packages:   $OPTIONAL_REQUIREMENTS"
fi
if [[ -n "$PYTHON_SPEC" ]]; then
    echo "Requested Python runtime:   $PYTHON_SPEC"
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
    echo "Homebrew is required. Install it from https://brew.sh and re-run this script." >&2
    exit 1
fi

# Resolve which Python runtime to use without modifying global Python symlinks.
resolve_python_formula_and_bin() {
    local spec="$1"
    if [[ -n "$spec" ]]; then
        if [[ -x "$spec" ]]; then
            PYTHON_BIN="$spec"
            PYTHON_FORMULA=""
            return 0
        fi
        PYTHON_FORMULA="$spec"
        if ! brew list --formula "$PYTHON_FORMULA" >/dev/null 2>&1; then
            echo "==> Installing requested Homebrew Python ($PYTHON_FORMULA)"
            brew install "$PYTHON_FORMULA"
        fi
        local prefix
        prefix="$(brew --prefix "$PYTHON_FORMULA")"
        for candidate in "$prefix/bin/python3" "$prefix/libexec/bin/python" "$prefix/bin/python3."*; do
            if [[ -x "$candidate" ]]; then
                PYTHON_BIN="$candidate"
                return 0
            fi
        done
        echo "[ERROR] Could not locate Python executable in $prefix" >&2
        exit 1
    fi

    # Prefer explicit versioned formulas already installed (3.14 -> 3.13 -> 3.15 -> python3)
    for formula in python@3.14 python@3.13 python@3.15; do
        if brew list --formula "$formula" >/dev/null 2>&1; then
            local prefix
            prefix="$(brew --prefix "$formula")"
            for candidate in "$prefix/bin/python3" "$prefix/libexec/bin/python"; do
                if [[ -x "$candidate" ]]; then
                    PYTHON_FORMULA="$formula"
                    PYTHON_BIN="$candidate"
                    return 0
                fi
            done
        fi
    done

    # None of the versioned formulas are installed yet; install python@3.14 for best wheel stability.
    PYTHON_FORMULA="python@3.14"
    echo "==> Installing Homebrew Python ($PYTHON_FORMULA)"
    brew install "$PYTHON_FORMULA"
    local prefix
    prefix="$(brew --prefix "$PYTHON_FORMULA")"
    if [[ -x "$prefix/libexec/bin/python" ]]; then
        PYTHON_BIN="$prefix/libexec/bin/python"
    else
        PYTHON_BIN="$prefix/bin/python3"
    fi
}

PYTHON_FORMULA=""
PYTHON_BIN=""
resolve_python_formula_and_bin "$PYTHON_SPEC"
echo "==> Selected Python runtime: $PYTHON_BIN ($("$PYTHON_BIN" --version 2>&1))"

echo "==> Ensuring required command-line tools (Poppler, QPDF, Tesseract)"
for tool_formula in poppler qpdf tesseract; do
    if brew list --formula "$tool_formula" >/dev/null 2>&1; then
        echo "  [OK] $tool_formula already installed"
    else
        brew install "$tool_formula"
    fi
done

if [[ $WITH_OPTIONAL -eq 1 ]]; then
    echo "==> Ensuring optional command-line tools (Ghostscript, OCRmyPDF)"
    for opt_formula in ghostscript ocrmypdf; do
        if brew list --formula "$opt_formula" >/dev/null 2>&1; then
            echo "  [OK] $opt_formula already installed"
        else
            brew install "$opt_formula" || echo "[WARNING] Optional Homebrew package $opt_formula failed to install."
        fi
    done
fi

# Check whether an existing virtual environment is healthy or broken (e.g. after Homebrew Python upgrade).
venv_is_healthy() {
    local venv_dir="$1"
    local py="$venv_dir/bin/python"
    [[ -x "$py" ]] || return 1
    "$py" -c "import sys, encodings; assert sys.version_info >= (3, 11)" >/dev/null 2>&1 || return 1
    "$py" -m pip --version >/dev/null 2>&1 || return 1
    return 0
}

mkdir -p "$APP_SUPPORT"

if [[ -d "$VENV" ]]; then
    if [[ $RECREATE_VENV -eq 1 ]]; then
        echo "==> Recreating virtual environment as requested at: $VENV"
        rm -rf "$VENV"
    elif venv_is_healthy "$VENV"; then
        echo "==> Reusing healthy existing virtual environment at: $VENV"
    else
        echo "[WARNING] Existing virtual environment at $VENV appears broken (for example after a Homebrew Python upgrade)."
        if [[ $AUTO_YES -eq 1 ]]; then
            echo "==> Recreating broken virtual environment automatically (--yes)"
            rm -rf "$VENV"
        else
            read -r -p "Recreate broken virtual environment at $VENV? [y/N] " fix_reply
            if [[ "$fix_reply" =~ ^[Yy]$ ]]; then
                rm -rf "$VENV"
            else
                echo "[ERROR] Cannot proceed with a broken virtual environment. Re-run with --recreate-venv." >&2
                exit 1
            fi
        fi
    fi
fi

if [[ ! -d "$VENV" ]]; then
    echo "==> Creating virtual environment at: $VENV"
    "$PYTHON_BIN" -m venv "$VENV"
fi

VENV_PYTHON="$VENV/bin/python"
if [[ ! -x "$VENV_PYTHON" ]]; then
    echo "[ERROR] Virtual environment Python is missing at $VENV_PYTHON" >&2
    exit 1
fi

# Prepend venv bin and selected Python libexec/bin immediately so build subprocesses
# (e.g. Meson/Ninja invoking `env python`) resolve the venv interpreter cleanly.
PYTHON_EXEC_DIR="$(cd "$(dirname "$PYTHON_BIN")" && pwd)"
export PATH="$VENV/bin:$PYTHON_EXEC_DIR:/opt/homebrew/bin:/usr/local/bin:$PATH"
export VIRTUAL_ENV="$VENV"

echo "==> Upgrading pip, setuptools, and wheel inside virtual environment"
"$VENV_PYTHON" -m pip install --upgrade pip setuptools wheel

echo "==> Installing required Python packages (preferring binary wheels)"
if [[ -f "$REQUIREMENTS" ]]; then
    "$VENV_PYTHON" -m pip install --prefer-binary -r "$REQUIREMENTS"
else
    "$VENV_PYTHON" -m pip install --prefer-binary \
        pymupdf pillow numpy pikepdf pypdf pdfplumber reportlab \
        pydantic jsonschema num2words fonttools pytest
fi

FAILED_OPTIONAL=()
if [[ $WITH_OPTIONAL -eq 1 ]]; then
    echo "==> Installing optional Python packages independently"
    OPTIONAL_PACKAGES=()
    if [[ -f "$OPTIONAL_REQUIREMENTS" ]]; then
        while IFS= read -r line; do
            trimmed="${line%%#*}"
            trimmed="${trimmed#"${trimmed%%[![:space:]]*}"}"
            trimmed="${trimmed%"${trimmed##*[![:space:]]}"}"
            if [[ -n "$trimmed" ]]; then
                OPTIONAL_PACKAGES+=("$trimmed")
            fi
        done < "$OPTIONAL_REQUIREMENTS"
    else
        OPTIONAL_PACKAGES=("opencv-python-headless" "pytesseract" "scikit-image")
    fi

    for package in "${OPTIONAL_PACKAGES[@]}"; do
        echo "  -> Installing optional package: $package"
        if "$VENV_PYTHON" -m pip install --prefer-binary "$package"; then
            echo "     [OK] $package installed"
        elif "$VENV_PYTHON" -m pip install --only-binary=:all: "$package" >/dev/null 2>&1; then
            echo "     [OK] $package installed (binary wheel)"
        else
            echo "     [WARNING] Failed to install optional package: $package"
            FAILED_OPTIONAL+=("$package")
        fi
    done
fi

echo "==> Checking Python dependency consistency (pip check)"
PIP_CHECK_OK=1
if ! "$VENV_PYTHON" -m pip check; then
    PIP_CHECK_OK=0
    echo "[WARNING] pip check reported dependency issues." >&2
fi

echo "==> Validating Python imports and generating Dependency Health Report"
set +e
"$VENV_PYTHON" - <<'PY'
import importlib
import importlib.metadata
import shutil
import sys

required_modules = [
    ("PyMuPDF", "pymupdf", "pymupdf", "Core PDF inspection, editing, and rendering"),
    ("Pillow", "PIL", "pillow", "Image decoding and page rasterization"),
    ("NumPy", "numpy", "numpy", "Pixel array comparison and image metrics"),
    ("PikePDF", "pikepdf", "pikepdf", "Low-level PDF structure and lossless save"),
    ("PyPDF", "pypdf", "pypdf", "PDF merge/split and metadata"),
    ("PDFPlumber", "pdfplumber", "pdfplumber", "Table and bounding-box extraction"),
    ("ReportLab", "reportlab", "reportlab", "Generated reports and table drafts"),
    ("Pydantic", "pydantic", "pydantic", "Modification plan schema validation"),
    ("JSONSchema", "jsonschema", "jsonschema", "JSON Schema validation"),
    ("Num2Words", "num2words", "num2words", "Monetary amount-in-words conversion"),
    ("FontTools", "fontTools", "fonttools", "Font metrics and glyph coverage"),
    ("Pytest", "pytest", "pytest", "Automated Python test suite"),
]

optional_modules = [
    ("OpenCV", "cv2", "opencv-python-headless", "Scanned deskew/preprocessing & fast SSIM"),
    ("PyTesseract", "pytesseract", "pytesseract", "Secondary OCR fallback"),
    ("scikit-image", "skimage", "scikit-image", "Primary SSIM metric (OpenCV/NumPy fallback available)"),
]

cli_tools = [
    ("pdfinfo", "Poppler PDF info"),
    ("pdftotext", "Poppler text extraction"),
    ("pdftoppm", "Poppler rasterization"),
    ("pdfsig", "Poppler digital signature inspection"),
    ("qpdf", "QPDF structural validation"),
    ("tesseract", "Tesseract secondary OCR"),
    ("gs", "Ghostscript compression (optional)"),
    ("ocrmypdf", "OCRmyPDF searchable PDF layer (optional)"),
]

def pkg_version(dist_name: str, mod) -> str:
    try:
        return importlib.metadata.version(dist_name)
    except Exception:
        return getattr(mod, "__version__", "installed")

print(f"Python Runtime : {sys.version.split()[0]} ({sys.executable})")
print("------------------------------------------------------------------------")
failed_required = []
missing_optional = []

for label, mod_name, dist_name, feature in required_modules:
    try:
        mod = importlib.import_module(mod_name)
        ver = pkg_version(dist_name, mod)
        print(f"  [OK]       {label:<16} {ver:<14} {feature}")
    except Exception as exc:
        failed_required.append((label, feature, str(exc)))
        print(f"  [FAILED]   {label:<16} {'missing':<14} {feature} ({exc})")

for label, mod_name, dist_name, feature in optional_modules:
    try:
        mod = importlib.import_module(mod_name)
        ver = pkg_version(dist_name, mod)
        print(f"  [OPTIONAL] {label:<16} {ver:<14} {feature}")
    except Exception as exc:
        missing_optional.append((label, feature, str(exc)))
        print(f"  [DEGRADED] {label:<16} {'missing':<14} {feature}")

print("\nCLI Tools:")
for binary, desc in cli_tools:
    path = shutil.which(binary)
    status = f"[OK] {path}" if path else "[MISSING]"
    print(f"  {binary:<12} {status:<45} ({desc})")

print("------------------------------------------------------------------------")
if missing_optional:
    print("Unavailable / Degraded Optional Features:")
    for label, feature, _ in missing_optional:
        print(f"  - {label}: {feature}")
if failed_required:
    print("\nFAILED Required Dependencies:")
    for label, feature, err in failed_required:
        print(f"  - {label}: {err}")
    sys.exit(1)
print("Dependency Health Report: ALL REQUIRED DEPENDENCIES HEALTHY")
PY
IMPORT_STATUS=$?
set -e

if (( ${#FAILED_OPTIONAL[@]} > 0 )); then
    echo "[WARNING] Some optional packages failed to install: ${FAILED_OPTIONAL[*]}"
    echo "[INFO] Core PDF editing, layout, validation, and OpenCV/NumPy comparison remain available."
fi

if [[ $IMPORT_STATUS -ne 0 || $PIP_CHECK_OK -ne 1 ]]; then
    echo "[ERROR] Dependency validation failed." >&2
    exit 1
fi

echo
echo "Done. Virtual environment is ready at: $VENV"
