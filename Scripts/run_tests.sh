#!/usr/bin/env bash
# Run the deterministic Python engine test-suite (and optionally Swift XCTests).
# Usage: Scripts/run_tests.sh [--with-swift] [pytest-args...]
set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

RUN_SWIFT=0
PYTEST_ARGS=()
for arg in "$@"; do
    if [[ "$arg" == "--with-swift" ]]; then
        RUN_SWIFT=1
    else
        PYTEST_ARGS+=("$arg")
    fi
done

PRIMARY="$HOME/Library/Application Support/AairaPDFStudio/python-env/bin/python"
LEGACY="$HOME/Library/Application Support/AIPDFEditor/python-env/bin/python"
if [[ -x "$PRIMARY" ]]; then
    PYTHON="$PRIMARY"
elif [[ -x "$LEGACY" ]]; then
    PYTHON="$LEGACY"
else
    PYTHON="$(command -v python3)"
fi

echo "Using Python: $PYTHON"
(
    cd "$ROOT/Resources/Python"
    "$PYTHON" -m pytest ${PYTEST_ARGS[@]+"${PYTEST_ARGS[@]}"}
)

if [[ $RUN_SWIFT -eq 1 ]]; then
    echo
    echo "Running Swift unit tests (AairaPDFStudioTests)…"
    xcodebuild \
        -project "$ROOT/AairaPDFStudio.xcodeproj" \
        -scheme AairaPDFStudio \
        -destination "platform=macOS,arch=arm64" \
        -only-testing:AairaPDFStudioTests \
        CODE_SIGN_IDENTITY="-" \
        test
fi
