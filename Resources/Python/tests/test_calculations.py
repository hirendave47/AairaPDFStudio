"""Deterministic financial engine tests (Decimal only, no floats)."""

from __future__ import annotations

from decimal import Decimal

import pytest

from calculations import (amount_in_words, calculate_document, format_indian,
                          format_international, money, reconcile, reconcile_pages)


@pytest.mark.parametrize("amount,expected", [
    (49694.92, "49,694.92"),
    ("130915.25", "1,30,915.25"),
    (399790.00, "3,99,790.00"),
    (10000000, "1,00,00,000.00"),
    (-1234.5, "-1,234.50"),
    (999, "999.00"),
])
def test_indian_grouping(amount, expected):
    assert format_indian(amount) == expected


@pytest.mark.parametrize("amount,expected", [
    (130915.25, "130,915.25"),
    (399790, "399,790.00"),
])
def test_international_grouping(amount, expected):
    assert format_international(amount) == expected


def test_money_uses_configurable_rounding_modes():
    assert money("10.005") == Decimal("10.01")
    assert money(10.004) == Decimal("10.00")
    assert money("10.005", mode="half_even") == Decimal("10.00")
    assert money("10.015", mode="half_even") == Decimal("10.02")
    assert money("10.009", mode="down") == Decimal("10.00")


def test_amount_in_words_indian():
    assert amount_in_words(49694.92) == (
        "Forty-nine thousand six hundred ninety-four rupees and ninety-two paise only"
    )
    assert amount_in_words(1, "INR") == "One rupee only"
    assert amount_in_words("1.01", "INR") == "One rupee and one paisa only"


def test_amount_in_words_international():
    assert amount_in_words(1234.5, "USD") == (
        "One thousand two hundred thirty-four dollars and fifty cents only"
    )


def test_line_calculation_with_cgst_sgst_no_penny_drift():
    result = calculate_document({
        "items": [
            {"description": "Widget", "quantity": 2, "unit_price": "100.00", "tax_rate": 18},
            {"description": "Gadget", "quantity": 1, "unit_price": "49694.92", "tax_rate": 18},
        ],
        "tax_mode": "cgst_sgst",
    })
    assert result["subtotal"] == "49894.92"
    assert result["tax_total"] == "8981.09"
    assert Decimal(result["grand_total"]) == Decimal("58876.01")
    cgst = Decimal(result["tax_breakup"]["cgst"])
    sgst = Decimal(result["tax_breakup"]["sgst"])
    assert cgst + sgst == Decimal(result["tax_total"])
    assert result["tax_breakup"]["cgst"] == "4490.55"
    assert result["tax_breakup"]["sgst"] == "4490.54"
    assert result["reconciles"] is True
    assert result["amount_in_words"].startswith("Fifty-eight thousand")


def test_discount_percent_and_igst():
    result = calculate_document({
        "items": [{"quantity": 1, "unit_price": 1000, "discount_percent": 10,
                   "tax_rate": 18}],
        "tax_mode": "igst",
    })
    line = result["lines"][0]
    assert line["discount"] == "100.00"
    assert line["taxable"] == "900.00"
    assert line["tax"] == "162.00"
    assert result["tax_breakup"]["igst"] == "162.00"
    assert result["grand_total"] == "1062.00"


def test_vat_mode_and_tax_by_rate():
    result = calculate_document({
        "items": [
            {"description": "Service A", "quantity": 1, "unit_price": "200.00", "tax_rate": 20, "page": 1},
            {"description": "Book B", "quantity": 2, "unit_price": "50.00", "tax_rate": 5, "page": 2},
        ],
        "tax_mode": "vat",
        "currency": "GBP",
        "expected_total": "345.00",
    })
    assert result["tax_breakup"]["vat"] == "45.00"
    assert result["grand_total"] == "345.00"
    assert result["reconciles"] is True
    assert result["expected_reconciliation"]["matches"] is True
    assert "20" in result["tax_by_rate"] or "20.00" in result["tax_by_rate"]


def test_round_off_reconciles():
    result = calculate_document({
        "items": [{"quantity": 1, "unit_price": "99.60", "tax_rate": 0}],
        "round_off": True,
        "round_to": 1,
    })
    assert result["grand_total"] == "100.00"
    assert result["round_off"] == "0.40"
    assert result["reconciles"] is True


def test_total_scope_rounding_defers_line_rounding():
    result = calculate_document({
        "items": [{"quantity": 3, "unit_price": "33.333", "tax_rate": 0}],
        "rounding": "total",
    })
    assert result["subtotal"] == "100.00"
    assert result["grand_total"] == "100.00"


def test_document_total_and_page_reconciliation_helpers():
    assert reconcile(["10.10", "20.20"], "30.30")["matches"] is True
    assert reconcile(["10.10", "20.20"], "30.31")["matches"] is False
    page_check = reconcile_pages({1: "100.00", 2: "250.50"}, "350.50")
    assert page_check["matches"] is True
