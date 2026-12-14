"""Tests for strict modification plan and operation schema validation."""

from __future__ import annotations

import pytest

from common import EngineError
from schemas import validate_operation_dict, validate_plan_payload


def test_accepts_valid_plan():
    payload = {
        "schema_version": "1.0",
        "summary": "Remove draft stamp and add page numbers",
        "operations": [
            {"id": "op-1", "type": "remove_text", "pages": "all", "target_text": "DRAFT", "match": "exact"},
            {"id": "op-2", "type": "add_page_numbers", "pages": "1-3", "position": "bottom_center"},
        ],
    }
    res = validate_plan_payload(payload, page_count=3)
    assert res["valid"] is True
    assert res["operation_count"] == 2


def test_rejects_unknown_operation():
    with pytest.raises(EngineError) as exc:
        validate_operation_dict({"id": "op-1", "type": "exec_shell", "cmd": "ls"}, page_count=2)
    assert exc.value.code == "unknown_operation"


def test_rejects_unknown_extra_parameter():
    with pytest.raises(EngineError) as exc:
        validate_operation_dict(
            {"id": "op-1", "type": "remove_text", "pages": 1, "target_text": "DRAFT", "evil_flag": True},
            page_count=2,
        )
    assert exc.value.code == "unsupported_parameter"


def test_rejects_paths_unless_allowed():
    with pytest.raises(EngineError) as exc:
        validate_operation_dict(
            {"id": "op-1", "type": "extract_pages", "pages": [1], "output": "/tmp/escape.pdf"},
            page_count=2,
            allow_paths=False,
        )
    assert exc.value.code == "invalid_path"

    with pytest.raises(EngineError) as exc:
        validate_operation_dict(
            {"id": "op-1", "type": "merge_documents", "files": ["/tmp/a.pdf"]},
            page_count=2,
            allow_paths=False,
        )
    assert exc.value.code == "invalid_path"

    ok = validate_operation_dict(
        {"id": "op-1", "type": "merge_documents", "files": ["/tmp/a.pdf"]},
        page_count=2,
        allow_paths=True,
    )
    assert ok["type"] == "merge_documents"


def test_rejects_delete_all_pages_and_bad_reorder():
    with pytest.raises(EngineError):
        validate_operation_dict({"id": "op-1", "type": "delete_pages", "pages": "1-2"}, page_count=2)
    with pytest.raises(EngineError):
        validate_operation_dict({"id": "op-1", "type": "reorder_pages", "order": [1, 1]}, page_count=2)


def test_rejects_invalid_rect_angle_and_opacity():
    with pytest.raises(EngineError):
        validate_operation_dict({"id": "op-1", "type": "redact_region", "pages": 1, "bbox": [50, 50, 10, 80]}, page_count=1)
    with pytest.raises(EngineError):
        validate_operation_dict({"id": "op-1", "type": "rotate_pages", "pages": 1, "angle": 45}, page_count=1)
    with pytest.raises(EngineError):
        validate_operation_dict({"id": "op-1", "type": "add_watermark", "pages": 1, "text": "X", "opacity": 1.5}, page_count=1)


def test_rejects_duplicate_ids_and_empty_operations():
    with pytest.raises(EngineError):
        validate_plan_payload({"operations": []}, page_count=1)
    with pytest.raises(EngineError):
        validate_plan_payload(
            {
                "operations": [
                    {"id": "dup", "type": "rotate_pages", "pages": 1, "angle": 90},
                    {"id": "dup", "type": "rotate_pages", "pages": 1, "angle": 180},
                ]
            },
            page_count=1,
        )


def test_accepts_new_operations():
    payload = {
        "operations": [
            {"id": "op-1", "type": "redact_region", "pages": 1, "bbox": [10, 10, 100, 40]},
            {"id": "op-2", "type": "convert_amount_to_words", "amount": 1250.50, "currency": "INR", "system": "indian"},
            {"id": "op-3", "type": "extract_text", "pages": "all"},
            {"id": "op-4", "type": "extract_tables", "pages": 1},
            {"id": "op-5", "type": "run_ocr", "pages": 1, "dpi": 200, "language": "eng"},
            {"id": "op-6", "type": "generate_corrected_draft", "title": "Revision Draft"},
        ]
    }
    res = validate_plan_payload(payload, page_count=2)
    assert res["operation_count"] == 6
