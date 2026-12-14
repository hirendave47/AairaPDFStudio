#!/usr/bin/env bash
# Build the ARM64 macOS application and stage it in build/.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

CONFIGURATION="${1:-Release}"
DERIVED="$ROOT/build/DerivedData"
OUTPUT="$ROOT/build"

echo "Building Aaira PDF Studio ($CONFIGURATION)…"
xcodebuild \
    -project AairaPDFStudio.xcodeproj \
    -scheme AairaPDFStudio \
    -configuration "$CONFIGURATION" \
    -derivedDataPath "$DERIVED" \
    ARCHS=arm64 \
    ONLY_ACTIVE_ARCH=NO \
    CODE_SIGN_IDENTITY="-" \
    build

APP="$DERIVED/Build/Products/$CONFIGURATION/Aaira PDF Studio.app"
if [[ ! -d "$APP" ]]; then
    echo "Build finished but the app bundle was not found at: $APP"
    exit 1
fi

STAGED="$OUTPUT/Aaira PDF Studio.app"
rm -rf "$STAGED"
cp -R "$APP" "$OUTPUT/"

# Strip development test files and Python bytecode caches before signing.
PY_RES="$STAGED/Contents/Resources/Python"
if [[ -d "$PY_RES" ]]; then
    rm -rf "$PY_RES/tests" "$PY_RES/.pytest_cache"
    find "$PY_RES" -type d -name "__pycache__" -exec rm -rf {} +
    find "$PY_RES" -type f \( -name "*.pyc" -o -name "*.pyo" \) -delete
fi

echo "Staged: $STAGED"
codesign --force --deep --sign - "$STAGED" 2>/dev/null || true
