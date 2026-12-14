"""Shared helpers for the Aaira PDF Studio deterministic PDF engine.

All functions are pure/deterministic: no network access, no arbitrary code
execution. The engine only performs the operations explicitly requested by the
Swift application and never interprets user or model instructions.
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import time
from pathlib import Path

# Homebrew locations are probed explicitly because a GUI application does not
# inherit the interactive shell PATH.
EXTRA_BIN_DIRS = [
    "/opt/homebrew/bin",
    "/usr/local/bin",
    "/opt/local/bin",
    "/usr/bin",
    "/bin",
]


class EngineError(Exception):
    """Raised for expected, user-facing engine failures."""

    def __init__(self, message: str, code: str = "engine_error", details=None):
        super().__init__(message)
        self.message = message
        self.code = code
        self.details = details or {}


def find_tool(name: str) -> str | None:
    """Locate an executable using PATH plus well-known Homebrew locations."""
    found = shutil.which(name)
    if found:
        return found
    for directory in EXTRA_BIN_DIRS:
        candidate = Path(directory) / name
        if candidate.is_file() and os.access(candidate, os.X_OK):
            return str(candidate)
    return None


def run_tool(args: list[str], timeout: float = 120.0, input_bytes: bytes | None = None,
             env: dict | None = None) -> dict:
    """Run a CLI tool safely with an argument array (never a shell string)."""
    merged_env = None
    if env:
        merged_env = {**os.environ, **env}
    try:
        proc = subprocess.run(
            args,
            capture_output=True,
            timeout=timeout,
            input=input_bytes,
            env=merged_env,
        )
    except FileNotFoundError as exc:
        raise EngineError(f"Required tool not found: {args[0]}", "missing_tool",
                          {"tool": args[0]}) from exc
    except subprocess.TimeoutExpired as exc:
        raise EngineError(f"Tool timed out after {timeout:.0f}s: {args[0]}",
                          "tool_timeout", {"tool": args[0]}) from exc
    return {
        "exit_code": proc.returncode,
        "stdout": proc.stdout.decode("utf-8", "replace"),
        "stderr": proc.stderr.decode("utf-8", "replace"),
    }


def resolve_pages(spec, page_count: int) -> list[int]:
    """Resolve a page specification to a sorted list of 1-based page numbers.

    Accepts: int, list of ints, "all", "odd", "even", ranges ("1-3,5").
    """
    if page_count <= 0:
        return []
    if spec is None or spec == "all":
        return list(range(1, page_count + 1))
    if isinstance(spec, int):
        result = [spec]
    elif isinstance(spec, str):
        text = spec.strip().lower()
        if text in ("all", ""):
            return list(range(1, page_count + 1))
        if text == "odd":
            return [p for p in range(1, page_count + 1) if p % 2 == 1]
        if text == "even":
            return [p for p in range(1, page_count + 1) if p % 2 == 0]
        result = []
        for chunk in text.replace(" ", "").split(","):
            if not chunk:
                continue
            if "-" in chunk:
                start, _, end = chunk.partition("-")
                result.extend(range(int(start), int(end) + 1))
            else:
                result.append(int(chunk))
    elif isinstance(spec, (list, tuple)):
        result = []
        for item in spec:
            if isinstance(item, str) and "-" in item:
                start, _, end = item.partition("-")
                result.extend(range(int(start), int(end) + 1))
            else:
                result.append(int(item))
    else:
        raise EngineError(f"Unsupported page specification: {spec!r}", "invalid_pages")

    cleaned = []
    for page in result:
        if page < 1 or page > page_count:
            raise EngineError(
                f"Page {page} is out of range (document has {page_count} pages)",
                "invalid_page",
                {"page": page, "page_count": page_count},
            )
        if page not in cleaned:
            cleaned.append(page)
    return sorted(cleaned)


def parse_color(value, default=(0.0, 0.0, 0.0)) -> tuple[float, float, float]:
    """Parse a colour from "#RRGGBB", [r,g,b] (0-1 or 0-255) or a name."""
    named = {
        "black": (0.0, 0.0, 0.0),
        "white": (1.0, 1.0, 1.0),
        "red": (0.85, 0.1, 0.1),
        "grey": (0.5, 0.5, 0.5),
        "gray": (0.5, 0.5, 0.5),
        "blue": (0.1, 0.2, 0.7),
    }
    if value is None:
        return default
    if isinstance(value, str):
        text = value.strip().lower()
        if text in named:
            return named[text]
        if text.startswith("#") and len(text) == 7:
            return tuple(int(text[i:i + 2], 16) / 255.0 for i in (1, 3, 5))  # type: ignore[return-value]
        raise EngineError(f"Unsupported colour value: {value!r}", "invalid_color")
    if isinstance(value, (list, tuple)) and len(value) == 3:
        vals = [float(v) for v in value]
        if max(vals) > 1.0:
            vals = [v / 255.0 for v in vals]
        return (vals[0], vals[1], vals[2])
    raise EngineError(f"Unsupported colour value: {value!r}", "invalid_color")


def normalize_whitespace(text: str) -> str:
    return " ".join(text.replace("\u00ad", "").split())


def sanitize_path(path: str) -> Path:
    """Resolve a filesystem path and reject anything that escapes the workspace.

    Only absolute paths are accepted. The caller (Swift app) always passes paths
    inside the job directory it created.
    """
    if not path:
        raise EngineError("Missing filesystem path", "invalid_path")
    if not os.path.isabs(path):
        raise EngineError(f"Path must be absolute: {path}", "invalid_path")
    resolved = Path(path).expanduser().resolve()
    forbidden = {"/", str(Path.home())}
    if str(resolved) in forbidden:
        raise EngineError(f"Refusing to operate directly on: {resolved}", "invalid_path")
    return resolved


def sha256_file(path: str | Path) -> str:
    import hashlib

    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def write_json_response(payload: dict) -> None:
    sys.stdout.write(json.dumps(payload, ensure_ascii=False, default=str))
    sys.stdout.write("\n")
    sys.stdout.flush()


def log(message: str, level: str = "INFO") -> None:
    sys.stderr.write(f"[{level}] {message}\n")
    sys.stderr.flush()


class Timer:
    def __enter__(self):
        self.start = time.perf_counter()
        return self

    def __exit__(self, *exc):
        self.elapsed_ms = (time.perf_counter() - self.start) * 1000.0
        return False
