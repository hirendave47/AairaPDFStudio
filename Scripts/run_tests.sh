#!/usr/bin/env bash
# Run the deterministic engine test-suite in the dedicated virtual environment.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VENV="$HOME/Library/Application Support/AIPDFEditor/python-env"
PYTHON="$VENV/bin/python"
if [[ ! -x "$PYTHON" ]]; then
    PYTHON="$(command -v python3)"
fi

echo "Using: $PYTHON"
cd "$ROOT/Resources/Python"
exec "$PYTHON" -m pytest "$@"
