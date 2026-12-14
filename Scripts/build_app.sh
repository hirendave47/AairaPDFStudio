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

rm -rf "$OUTPUT/Aaira PDF Studio.app"
cp -R "$APP" "$OUTPUT/"
echo "Staged: $OUTPUT/Aaira PDF Studio.app"
codesign --force --deep --sign - "$OUTPUT/Aaira PDF Studio.app" 2>/dev/null || true
