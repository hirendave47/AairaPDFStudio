"""Shared helpers for the Aaira PDF Studio deterministic PDF engine.

All functions are pure/deterministic: no network access, no arbitrary code
execution. The engine only performs the operations explicitly requested by the
Swift application and never interprets user or model instructions.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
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

# Default safety limits (AGENTS.md §23)
MAX_PDF_BYTES_DEFAULT = 250 * 1024 * 1024        # 250 MB
MAX_PAGE_COUNT_DEFAULT = 500
MAX_IMAGE_PIXELS_DEFAULT = 100_000_000           # 100 MP per rendered page
MAX_DECOMPRESSED_BYTES_DEFAULT = 512 * 1024 * 1024
MIN_FREE_DISK_BYTES_DEFAULT = 100 * 1024 * 1024  # 100 MB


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

    Accepts: int, list of ints/ranges, "all", "odd", "even", ranges ("1-3,5").
    """
    if page_count <= 0:
        return []
    if spec is None or spec == "all":
        return list(range(1, page_count + 1))
    if isinstance(spec, bool):
        raise EngineError(f"Unsupported page specification: {spec!r}", "invalid_pages")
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
                start_s, _, end_s = chunk.partition("-")
                try:
                    start, end = int(start_s), int(end_s)
                except ValueError as exc:
                    raise EngineError(f"Invalid page range: {chunk!r}", "invalid_pages") from exc
                if start > end:
                    raise EngineError(f"Inverted page range: {chunk!r}", "invalid_pages")
                result.extend(range(start, end + 1))
            else:
                try:
                    result.append(int(chunk))
                except ValueError as exc:
                    raise EngineError(f"Invalid page number: {chunk!r}", "invalid_pages") from exc
    elif isinstance(spec, (list, tuple)):
        result = []
        for item in spec:
            if isinstance(item, bool):
                raise EngineError(f"Invalid page entry: {item!r}", "invalid_pages")
            if isinstance(item, str) and "-" in item:
                start_s, _, end_s = item.partition("-")
                try:
                    start, end = int(start_s), int(end_s)
                except ValueError as exc:
                    raise EngineError(f"Invalid page range: {item!r}", "invalid_pages") from exc
                if start > end:
                    raise EngineError(f"Inverted page range: {item!r}", "invalid_pages")
                result.extend(range(start, end + 1))
            else:
                try:
                    result.append(int(item))
                except (TypeError, ValueError) as exc:
                    raise EngineError(f"Invalid page entry: {item!r}", "invalid_pages") from exc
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
        "green": (0.1, 0.55, 0.2),
        "yellow": (0.95, 0.85, 0.15),
        "orange": (0.9, 0.48, 0.1),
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
            try:
                return tuple(int(text[i:i + 2], 16) / 255.0 for i in (1, 3, 5))  # type: ignore[return-value]
            except ValueError as exc:
                raise EngineError(f"Unsupported colour value: {value!r}", "invalid_color") from exc
        raise EngineError(f"Unsupported colour value: {value!r}", "invalid_color")
    if isinstance(value, (list, tuple)) and len(value) == 3:
        vals = [float(v) for v in value]
        if max(vals) > 1.0:
            vals = [v / 255.0 for v in vals]
        if any(v < 0.0 or v > 1.0 for v in vals):
            raise EngineError(f"Colour channel out of range: {value!r}", "invalid_color")
        return (vals[0], vals[1], vals[2])
    raise EngineError(f"Unsupported colour value: {value!r}", "invalid_color")


def normalize_whitespace(text: str) -> str:
    return " ".join(text.replace("\u00ad", "").split())


def sanitize_path(path: str | Path, allowed_roots: list[str | Path] | None = None) -> Path:
    """Resolve a filesystem path and reject anything outside allowed roots.

    Only absolute paths are accepted. When ``allowed_roots`` is provided the
    resolved path must stay inside at least one root directory.
    """
    raw = str(path) if isinstance(path, Path) else path
    if not raw or not isinstance(raw, str):
        raise EngineError("Missing filesystem path", "invalid_path")
    if "\x00" in raw:
        raise EngineError("Filesystem path contains null byte", "invalid_path")
    if not os.path.isabs(raw):
        raise EngineError(f"Path must be absolute: {raw}", "invalid_path")
    resolved = Path(raw).expanduser().resolve()
    forbidden = {"/", str(Path.home().resolve())}
    if str(resolved) in forbidden:
        raise EngineError(f"Refusing to operate directly on: {resolved}", "invalid_path")
    if allowed_roots is not None:
        roots = [Path(root).expanduser().resolve() for root in allowed_roots]
        if not any(resolved == root or resolved.is_relative_to(root) for root in roots):
            raise EngineError(
                f"Path escapes the permitted job workspace: {resolved.name}",
                "invalid_path",
            )
    return resolved


def check_disk_space(directory: str | Path, min_free_bytes: int = MIN_FREE_DISK_BYTES_DEFAULT) -> None:
    """Raise ``insufficient_disk_space`` if free space drops below threshold."""
    probe = Path(directory).expanduser().resolve()
    while not probe.exists() and probe != probe.parent:
        probe = probe.parent
    usage = shutil.disk_usage(probe)
    if usage.free < min_free_bytes:
        free_mb = round(usage.free / (1024 * 1024), 1)
        need_mb = round(min_free_bytes / (1024 * 1024), 1)
        raise EngineError(
            f"Insufficient disk space ({free_mb} MB free; at least {need_mb} MB required).",
            "insufficient_disk_space",
            {"free_bytes": usage.free, "required_bytes": min_free_bytes},
        )


def validate_pdf_size(path: Path, max_bytes: int = MAX_PDF_BYTES_DEFAULT) -> int:
    """Return file size or raise ``file_too_large`` if it exceeds ``max_bytes``."""
    size = os.path.getsize(path)
    if max_bytes > 0 and size > max_bytes:
        raise EngineError(
            f"PDF size ({size / (1024 * 1024):.1f} MB) exceeds the {max_bytes / (1024 * 1024):.0f} MB limit.",
            "file_too_large",
            {"size": size, "max_bytes": max_bytes},
        )
    return size


def sanitize_log_text(text: str) -> str:
    """Scrub user home directory paths and credential tokens from diagnostics."""
    home = str(Path.home())
    cleaned = text.replace(home, "~")
    cleaned = re.sub(r"/Users/[^/\s]+", "/Users/<redacted>", cleaned)
    cleaned = re.sub(r"(?i)\bBearer\s+[A-Za-z0-9._~+/=-]+", "Bearer <redacted>", cleaned)
    return re.sub(r"\bsk-[A-Za-z0-9_-]{8,}\b", "sk-<redacted>", cleaned)


def sha256_file(path: str | Path) -> str:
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
    sys.stderr.write(f"[{level}] {sanitize_log_text(message)}\n")
    sys.stderr.flush()


def emit_progress(step: int, total: int, message: str) -> None:
    """Emit a lightweight structured progress line on stderr."""
    sys.stderr.write(f"[PROGRESS] {step}/{total} {sanitize_log_text(message)}\n")
    sys.stderr.flush()


class Timer:
    def __enter__(self):
        self.start = time.perf_counter()
        return self

    def __exit__(self, *exc):
        self.elapsed_ms = (time.perf_counter() - self.start) * 1000.0
        return False
