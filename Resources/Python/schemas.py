"""Strict Pydantic (with jsonschema / stdlib fallback) plan validation.

Every modification plan and execution operation passes through this module so
unknown operation types, unsupported extra fields, malformed boxes, invalid
page selectors, and unauthorized filesystem paths are rejected inside Python
independently of the Swift validator (AGENTS.md §11).
"""

from __future__ import annotations

import math
from typing import Any

from common import EngineError, resolve_pages

ALLOWED_OPERATION_TYPES = {
    "remove_text",
    "replace_text",
    "add_text",
    "add_page_numbers",
    "add_watermark",
    "add_header_footer",
    "add_annotation",
    "redact_region",
    "rotate_pages",
    "delete_pages",
    "reorder_pages",
    "extract_pages",
    "split_document",
    "crop_pages",
    "merge_documents",
    "update_metadata",
    "fill_form",
    "compress",
    "add_searchable_text",
    "recalculate_totals",
    "convert_amount_to_words",
    "extract_text",
    "extract_tables",
    "run_ocr",
    "generate_corrected_draft",
}

OPERATION_ALLOWED_FIELDS: dict[str, set[str]] = {
    "remove_text": {"id", "type", "page", "pages", "target_text", "match", "padding", "fill",
                    "pixel_redaction", "ocr_language", "requires_review", "rationale"},
    "replace_text": {"id", "type", "page", "pages", "target_text", "replacement_text", "match",
                     "bbox", "padding", "fill", "text_color", "font", "font_size", "align",
                     "requires_review", "rationale"},
    "add_text": {"id", "type", "page", "pages", "text", "replacement_text", "bbox", "font",
                 "font_size", "color", "align", "requires_review", "rationale"},
    "add_page_numbers": {"id", "type", "page", "pages", "position", "start", "font_size",
                         "margin", "format", "color", "skip_first_page",
                         "requires_review", "rationale"},
    "add_watermark": {"id", "type", "page", "pages", "text", "font_size", "opacity",
                      "rotation", "color", "requires_review", "rationale"},
    "add_header_footer": {"id", "type", "page", "pages", "header", "footer", "font_size",
                          "color", "margin", "requires_review", "rationale"},
    "add_annotation": {"id", "type", "page", "pages", "annotation", "target_text", "match",
                       "bbox", "note", "text", "author", "requires_review", "rationale"},
    "redact_region": {"id", "type", "page", "pages", "bbox", "fill", "pixel_redaction",
                      "requires_review", "rationale"},
    "rotate_pages": {"id", "type", "page", "pages", "angle", "requires_review", "rationale"},
    "delete_pages": {"id", "type", "page", "pages", "requires_review", "rationale"},
    "reorder_pages": {"id", "type", "order", "requires_review", "rationale"},
    "extract_pages": {"id", "type", "page", "pages", "output", "requires_review", "rationale"},
    "split_document": {"id", "type", "parts", "every", "requires_review", "rationale"},
    "crop_pages": {"id", "type", "page", "pages", "margin", "box", "requires_review", "rationale"},
    "merge_documents": {"id", "type", "files", "output", "requires_review", "rationale"},
    "update_metadata": {"id", "type", "title", "author", "subject", "keywords", "creator",
                        "producer", "requires_review", "rationale"},
    "fill_form": {"id", "type", "fields", "flatten", "requires_review", "rationale"},
    "compress": {"id", "type", "level", "image_quality", "output", "requires_review", "rationale"},
    "add_searchable_text": {"id", "type", "language", "output", "requires_review", "rationale"},
    "recalculate_totals": {"id", "type", "calculation", "items", "lines", "tax_mode",
                           "rounding", "rounding_mode", "round_off", "round_to", "currency",
                           "expected_total", "requires_review", "rationale"},
    "convert_amount_to_words": {"id", "type", "amount", "currency", "system",
                                "requires_review", "rationale"},
    "extract_text": {"id", "type", "page", "pages", "requires_review", "rationale"},
    "extract_tables": {"id", "type", "page", "pages", "requires_review", "rationale"},
    "run_ocr": {"id", "type", "page", "pages", "dpi", "language", "preprocess",
                "requires_review", "rationale"},
    "generate_corrected_draft": {"id", "type", "title", "subtitle", "notes", "calculation",
                                 "items", "currency", "output", "requires_review", "rationale"},
}

ALL_KNOWN_FIELDS = set().union(*OPERATION_ALLOWED_FIELDS.values())
VALID_MATCH_MODES = {"exact", "contains", "regex"}
VALID_ANNOTATIONS = {"highlight", "underline", "note"}
VALID_COMPRESS_LEVELS = {"lossless", "balanced", "screen", "ebook", "printer", "prepress"}
VALID_TAX_MODES = {"cgst_sgst", "igst", "vat", "none"}
VALID_ROUNDING_SCOPES = {"line", "total"}
VALID_ROUNDING_MODES = {"half_up", "half_even", "down"}
VALID_POSITIONS = {
    "bottom_center", "bottom_centre", "bottom_left", "bottom_right",
    "top_center", "top_centre", "top_left", "top_right",
}

PLAN_JSON_SCHEMA: dict[str, Any] = {
    "type": "object",
    "required": ["operations"],
    "properties": {
        "schema_version": {"type": "string"},
        "document_type": {"type": ["string", "null"]},
        "summary": {"type": "string"},
        "operations": {
            "type": "array",
            "minItems": 1,
            "maxItems": 60,
            "items": {"type": "object", "required": ["type"]},
        },
        "warnings": {"type": "array", "items": {"type": "string"}},
        "limitations": {"type": "array", "items": {"type": "string"}},
        "notes": {"type": "array", "items": {"type": "string"}},
        "requires_review": {"type": "boolean"},
        "validation_required": {"type": "boolean"},
    },
}

try:
    from pydantic import BaseModel, ConfigDict, Field, ValidationError

    class _OperationEnvelope(BaseModel):
        model_config = ConfigDict(extra="allow")
        type: str = Field(min_length=1)
        id: str | None = None
        requires_review: bool | None = None
        rationale: str | None = None

    class _PlanEnvelope(BaseModel):
        model_config = ConfigDict(extra="allow")
        schema_version: str = "1.0"
        document_type: str | None = None
        summary: str = ""
        operations: list[_OperationEnvelope] = Field(min_length=1, max_length=60)
        warnings: list[str] = Field(default_factory=list)
        limitations: list[str] = Field(default_factory=list)
        notes: list[str] = Field(default_factory=list)
        requires_review: bool | None = None
        validation_required: bool | None = None

    _HAS_PYDANTIC = True
except Exception:  # pragma: no cover - optional in minimal runtimes
    _HAS_PYDANTIC = False
    ValidationError = Exception  # type: ignore[misc,assignment]


def _check_rect(value: Any, field: str, op_id: str) -> None:
    if isinstance(value, dict):
        coords = [value.get("x0"), value.get("y0"), value.get("x1"), value.get("y1")]
    elif isinstance(value, (list, tuple)) and len(value) == 4:
        coords = list(value)
    else:
        raise EngineError(f"{op_id}: '{field}' must be a 4-number rectangle [x0, y0, x1, y1]",
                          "invalid_rect", {"operation": op_id, "field": field})
    try:
        nums = [float(v) for v in coords]
    except (TypeError, ValueError) as exc:
        raise EngineError(f"{op_id}: '{field}' coordinates must be numeric",
                          "invalid_rect", {"operation": op_id, "field": field}) from exc
    if any(not math.isfinite(n) for n in nums):
        raise EngineError(f"{op_id}: '{field}' coordinates must be finite",
                          "invalid_rect", {"operation": op_id, "field": field})
    if nums[2] <= nums[0] or nums[3] <= nums[1]:
        raise EngineError(f"{op_id}: '{field}' must have positive width and height",
                          "invalid_rect", {"operation": op_id, "field": field})


def _validate_calculation(calc: Any, op_id: str) -> None:
    if not isinstance(calc, dict):
        raise EngineError(f"{op_id}: 'calculation' must be an object", "invalid_operation")
    items = calc.get("items") or calc.get("lines")
    if items is not None and not isinstance(items, list):
        raise EngineError(f"{op_id}: calculation 'items' must be a list", "invalid_operation")
    tax_mode = calc.get("tax_mode")
    if tax_mode is not None and str(tax_mode).lower() not in VALID_TAX_MODES:
        raise EngineError(f"{op_id}: unsupported tax_mode {tax_mode!r}", "invalid_operation")
    rounding = calc.get("rounding")
    if rounding is not None and str(rounding).lower() not in VALID_ROUNDING_SCOPES:
        raise EngineError(f"{op_id}: unsupported rounding scope {rounding!r}", "invalid_operation")
    rounding_mode = calc.get("rounding_mode")
    if rounding_mode is not None and str(rounding_mode).lower() not in VALID_ROUNDING_MODES:
        raise EngineError(f"{op_id}: unsupported rounding_mode {rounding_mode!r}", "invalid_operation")


def validate_operation_dict(op: Any, index: int = 0, page_count: int | None = None,
                            allow_paths: bool = False) -> dict:
    """Validate one operation dictionary strictly and return it unchanged."""
    if not isinstance(op, dict):
        raise EngineError(f"Operation #{index + 1} must be a JSON object", "invalid_operation")

    op_id = str(op.get("id") or f"operation-{index + 1:03d}")
    op_type = op.get("type")
    if not isinstance(op_type, str) or op_type not in ALLOWED_OPERATION_TYPES:
        raise EngineError(f"Unknown operation type: {op_type!r}", "unknown_operation",
                          {"operation": op_id, "type": op_type})

    allowed = OPERATION_ALLOWED_FIELDS[op_type]
    unknown = sorted(k for k, v in op.items() if k not in allowed and v is not None)
    if unknown:
        raise EngineError(
            f"Operation {op_id} ({op_type}) contains unsupported parameter(s): {', '.join(unknown)}",
            "unsupported_parameter",
            {"operation": op_id, "type": op_type, "fields": unknown},
        )

    if not allow_paths:
        if op.get("output"):
            raise EngineError(
                f"Operation {op_id}: filesystem 'output' paths are not permitted in plans",
                "invalid_path",
                {"operation": op_id},
            )
        if op.get("files"):
            raise EngineError(
                f"Operation {op_id}: external 'files' paths are not permitted in AI plans",
                "invalid_path",
                {"operation": op_id},
            )

    if page_count is not None:
        if "pages" in op and op["pages"] is not None:
            resolve_pages(op["pages"], page_count)
        if "page" in op and op["page"] is not None:
            resolve_pages(op["page"], page_count)

    if op.get("match") is not None and op["match"] not in VALID_MATCH_MODES:
        raise EngineError(f"{op_id}: invalid match mode {op['match']!r}", "invalid_operation")
    if op.get("annotation") is not None and op["annotation"] not in VALID_ANNOTATIONS:
        raise EngineError(f"{op_id}: invalid annotation kind {op['annotation']!r}", "invalid_operation")
    if op.get("level") is not None and op["level"] not in VALID_COMPRESS_LEVELS:
        raise EngineError(f"{op_id}: invalid compression level {op['level']!r}", "invalid_operation")
    if op.get("position") is not None and op["position"] not in VALID_POSITIONS:
        raise EngineError(f"{op_id}: invalid position {op['position']!r}", "invalid_operation")

    if op.get("angle") is not None:
        if isinstance(op["angle"], bool):
            raise EngineError(f"{op_id}: rotation angle must be an integer", "invalid_operation")
        try:
            angle = int(op["angle"])
        except (TypeError, ValueError) as exc:
            raise EngineError(f"{op_id}: rotation angle must be an integer", "invalid_operation") from exc
        if angle % 90 != 0:
            raise EngineError("Rotation angle must be a multiple of 90", "invalid_operation")

    if op.get("opacity") is not None:
        opacity = float(op["opacity"])
        if not (0.0 <= opacity <= 1.0):
            raise EngineError(f"{op_id}: opacity must be between 0 and 1", "invalid_operation")

    if op.get("font_size") is not None and float(op["font_size"]) <= 0:
        raise EngineError(f"{op_id}: font_size must be positive", "invalid_operation")

    if op.get("bbox") is not None:
        _check_rect(op["bbox"], "bbox", op_id)
    if op.get("box") is not None:
        _check_rect(op["box"], "box", op_id)

    if op_type == "remove_text" and not (op.get("target_text") or "").strip():
        raise EngineError("remove_text requires 'target_text'", "invalid_operation")
    if op_type == "replace_text" and not (op.get("target_text") or "").strip():
        raise EngineError("replace_text requires 'target_text'", "invalid_operation")
    if op_type == "add_text" and not (op.get("text") or op.get("replacement_text")):
        raise EngineError("add_text requires 'text'", "invalid_operation")
    if op_type == "redact_region" and op.get("bbox") is None:
        raise EngineError("redact_region requires 'bbox'", "invalid_operation")
    if op_type == "add_header_footer" and not op.get("header") and not op.get("footer"):
        raise EngineError("add_header_footer requires 'header' or 'footer'", "invalid_operation")
    if op_type == "reorder_pages" and page_count is not None:
        order = op.get("order")
        if not isinstance(order, list) or len(order) != page_count or set(order) != set(range(1, page_count + 1)):
            raise EngineError(f"'order' must list all {page_count} pages exactly once",
                              "invalid_operation")
    if op_type == "delete_pages" and page_count is not None:
        target = resolve_pages(op.get("pages", op.get("page")), page_count)
        if len(target) >= page_count:
            raise EngineError("Cannot delete every page of the document", "invalid_operation")
    if op_type == "fill_form":
        fields = op.get("fields")
        if not isinstance(fields, dict) or not fields:
            raise EngineError("fill_form requires a 'fields' object", "invalid_operation")
    if op_type == "merge_documents":
        files = op.get("files")
        if not isinstance(files, list) or not files:
            raise EngineError("merge_documents requires 'files'", "invalid_operation")
    if op_type == "recalculate_totals":
        _validate_calculation(op.get("calculation") or op, op_id)
    if op_type == "convert_amount_to_words" and op.get("amount") is None:
        raise EngineError("convert_amount_to_words requires 'amount'", "invalid_operation")
    if op_type == "split_document" and op.get("every") is not None and int(op["every"]) <= 0:
        raise EngineError("split_document 'every' must be positive", "invalid_operation")

    return op


def validate_plan_payload(payload: dict, page_count: int | None = None,
                          allow_paths: bool = False) -> dict:
    """Validate a plan/execute arguments dict with Pydantic or jsonschema."""
    if not isinstance(payload, dict):
        raise EngineError("Plan payload must be a JSON object", "invalid_plan")

    raw_ops = payload.get("operations")
    if not isinstance(raw_ops, list) or not raw_ops:
        raise EngineError("No operations supplied", "invalid_operation")

    if len(raw_ops) > 60:
        raise EngineError(f"Too many operations ({len(raw_ops)}); maximum is 60", "invalid_plan")

    validator_used = "stdlib"
    if _HAS_PYDANTIC:
        validator_used = "pydantic"
        try:
            _PlanEnvelope.model_validate({
                "schema_version": str(payload.get("schema_version") or "1.0"),
                "document_type": payload.get("document_type"),
                "summary": str(payload.get("summary") or ""),
                "operations": raw_ops,
                "warnings": payload.get("warnings") or [],
                "limitations": payload.get("limitations") or [],
                "notes": payload.get("notes") or [],
                "requires_review": payload.get("requires_review"),
                "validation_required": payload.get("validation_required"),
            })
        except ValidationError as exc:
            raise EngineError(f"Plan schema validation failed: {exc.errors()[0]['msg']}",
                              "invalid_plan", {"errors": str(exc)[:1000]}) from exc
    else:
        try:
            import jsonschema

            validator_used = "jsonschema"
            jsonschema.validate(instance={"operations": raw_ops}, schema=PLAN_JSON_SCHEMA)
        except ImportError:
            pass
        except Exception as exc:
            raise EngineError(f"Plan JSON Schema validation failed: {exc}", "invalid_plan") from exc

    seen_ids: set[str] = set()
    validated = []
    for index, op in enumerate(raw_ops):
        if isinstance(op, dict) and op.get("id"):
            op_id = str(op["id"])
            if op_id in seen_ids:
                raise EngineError(f"Duplicate operation id: {op_id!r}", "invalid_plan")
            seen_ids.add(op_id)
        validated.append(validate_operation_dict(op, index=index, page_count=page_count,
                                                 allow_paths=allow_paths))

    return {"valid": True, "operation_count": len(validated), "validator": validator_used}
