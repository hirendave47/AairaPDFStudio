"""JSON stdio protocol tests for the engine entry point."""

from __future__ import annotations

import json
import subprocess
import sys
from pathlib import Path

ENGINE = Path(__file__).resolve().parent.parent


def run_engine(request: dict, *extra: str):
    process = subprocess.run(
        [sys.executable, str(ENGINE / "main.py"), *extra],
        input=json.dumps(request),
        capture_output=True,
        text=True,
        timeout=120,
    )
    return process, json.loads(process.stdout)


def test_envelope_shape():
    process, payload = run_engine({"command": "catalog"})
    assert process.returncode == 0
    assert payload["ok"] is True
    assert payload["command"] == "catalog"
    assert payload["error"] is None
    assert isinstance(payload["duration_ms"], (int, float))


def test_catalog_lists_registered_operations():
    _, payload = run_engine({"command": "catalog"})
    types = {operation["type"] for operation in payload["data"]["operations"]}
    assert {"remove_text", "add_page_numbers", "rotate_pages", "update_metadata"} <= types


def test_doctor_reports_tools():
    _, payload = run_engine({"command": "doctor"})
    tools = payload["data"]["tools"]
    assert "qpdf" in tools and "pdfinfo" in tools and "tesseract" in tools
    assert payload["data"]["python"]


def test_command_from_request_file(tmp_path):
    request_file = tmp_path / "request.json"
    request_file.write_text(json.dumps({"command": "catalog"}), encoding="utf-8")
    process = subprocess.run(
        [sys.executable, str(ENGINE / "main.py"), "--request", str(request_file)],
        capture_output=True,
        text=True,
        timeout=120,
    )
    payload = json.loads(process.stdout)
    assert process.returncode == 0
    assert payload["ok"] is True


def test_unknown_command_is_a_clean_error():
    process, payload = run_engine({"command": "delete_everything"})
    assert process.returncode == 2
    assert payload["ok"] is False
    assert payload["error"]["code"] == "unknown_command"


def test_missing_document_is_a_clean_error(tmp_path):
    process, payload = run_engine({
        "command": "inspect",
        "pdf": str(tmp_path / "missing.pdf"),
    })
    assert process.returncode == 2
    assert payload["error"]["code"] == "file_not_found"


def test_execute_requires_absolute_paths(tmp_path):
    _, payload = run_engine({
        "command": "execute",
        "pdf": "relative.pdf",
        "args": {"operations": [{"type": "add_page_numbers"}]},
    })
    assert payload["ok"] is False
    assert payload["error"]["code"] == "invalid_path"
