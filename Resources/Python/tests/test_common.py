"""Shared helper tests: page specs, colours, path hygiene."""

from __future__ import annotations

import pytest

from common import EngineError, normalize_whitespace, parse_color, resolve_pages, sanitize_path


def test_resolve_all_and_odd_even():
    assert resolve_pages(None, 5) == [1, 2, 3, 4, 5]
    assert resolve_pages("all", 3) == [1, 2, 3]
    assert resolve_pages("odd", 6) == [1, 3, 5]
    assert resolve_pages("even", 6) == [2, 4, 6]


def test_resolve_ranges_and_deduplication():
    assert resolve_pages("1-3,3,5", 6) == [1, 2, 3, 5]
    assert resolve_pages([1, "2-3"], 4) == [1, 2, 3]
    assert resolve_pages(2, 3) == [2]


def test_resolve_rejects_out_of_range():
    with pytest.raises(EngineError) as error:
        resolve_pages("9", 3)
    assert error.value.code == "invalid_page"


def test_parse_colour_formats():
    assert parse_color("#ff0000") == (1.0, 0.0, 0.0)
    assert parse_color([255, 0, 0]) == (1.0, 0.0, 0.0)
    assert parse_color("white") == (1.0, 1.0, 1.0)
    with pytest.raises(EngineError):
        parse_color("#12")


def test_sanitize_path_rejects_relative_and_root(tmp_path):
    with pytest.raises(EngineError):
        sanitize_path("relative/file.pdf")
    with pytest.raises(EngineError):
        sanitize_path("/")
    assert sanitize_path(str(tmp_path)) == tmp_path.resolve()


def test_normalize_whitespace_strips_soft_hyphens():
    assert normalize_whitespace("  UNSIGNED\u00ad  CORRECTED\tDRAFT ") == "UNSIGNED CORRECTED DRAFT"
