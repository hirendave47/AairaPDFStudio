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
    # Identical 9% CGST and 9% SGST rates produce equal tax components without silent penny-drift mutation.
    assert result["tax_breakup"]["cgst"] == "4490.54"
    assert result["tax_breakup"]["sgst"] == "4490.54"
    assert result["tax_total"] == "8981.08"
    assert Decimal(result["grand_total"]) == Decimal("58876.00")
    cgst = Decimal(result["tax_breakup"]["cgst"])
    sgst = Decimal(result["tax_breakup"]["sgst"])
    assert cgst == sgst
    assert cgst + sgst == Decimal(result["tax_total"])
    assert result["penny_drift_detected"] is False
    assert result["reconciles"] is True
    assert result["amount_in_words"].startswith("Fifty-eight thousand")

    # Explicit residual split mode must flag penny drift rather than hiding it silently.
    residual = calculate_document({
        "items": [
            {"description": "Widget", "quantity": 2, "unit_price": "100.00", "tax_rate": 18},
            {"description": "Gadget", "quantity": 1, "unit_price": "49694.92", "tax_rate": 18},
        ],
        "tax_mode": "cgst_sgst",
        "tax_split_policy": "split_combined_residual",
    })
    assert residual["tax_total"] == "8981.09"
    assert residual["tax_breakup"]["cgst"] == "4490.55"
    assert residual["tax_breakup"]["sgst"] == "4490.54"
    assert residual["penny_drift_detected"] is True
    assert residual["penny_drift_amount"] == "0.01"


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


def test_identical_cgst_sgst_fractional_and_multipage_reconciliation():
    result = calculate_document({
        "currency": "INR",
        "tax_mode": "cgst_sgst",
        "rounding": "line",
        "rounding_mode": "half_up",
        "round_off": True,
        "round_to": 1,
        "items": [
            {"description": "Part 1", "quantity": 3, "unit_price": "333.33", "tax_rate": 18, "page": 1},
            {"description": "Part 2", "quantity": 1, "unit_price": "19067.80", "tax_rate": 18, "page": 1},
            {"description": "Part 3", "quantity": 2, "unit_price": "7567.795", "tax_rate": 18, "page": 2},
            {"description": "Part 4", "quantity": 1, "unit_price": "49694.92", "tax_rate": 18, "page": 2},
        ],
    })
    assert result["reconciles"] is True
    assert result["reconciliation_issues"] == []
    assert result["penny_drift_detected"] is False
    assert result["tax_breakup"]["cgst"] == result["tax_breakup"]["sgst"]
    p1_sub = Decimal(result["page_subtotals"]["1"])
    p2_sub = Decimal(result["page_subtotals"]["2"])
    assert p1_sub + p2_sub == Decimal(result["subtotal"])
    p1_tax = Decimal(result["page_tax_totals"]["1"])
    p2_tax = Decimal(result["page_tax_totals"]["2"])
    assert p1_tax + p2_tax == Decimal(result["tax_total"])
    assert Decimal(result["subtotal"]) + Decimal(result["tax_total"]) + Decimal(result["round_off"]) == Decimal(result["grand_total"])
    assert result["amount_in_words"] == amount_in_words(result["grand_total"], "INR")


def test_aggregate_tax_rounding_reconciles_across_buckets():
    result = calculate_document({
        "currency": "INR",
        "tax_mode": "cgst_sgst",
        "rounding": "total",
        "items": [
            {"description": "A", "quantity": 1, "unit_price": "100.05", "tax_rate": 18, "page": 1},
            {"description": "B", "quantity": 1, "unit_price": "200.05", "tax_rate": 18, "page": 1},
            {"description": "C", "quantity": 1, "unit_price": "50.00", "tax_rate": 5, "page": 2},
        ],
    })
    assert result["reconciles"] is True
    assert Decimal(result["tax_breakup"]["cgst"]) == Decimal(result["tax_breakup"]["sgst"])
    bucket_tax_sum = sum(Decimal(v["total"]) for v in result["tax_by_rate"].values())
    assert bucket_tax_sum == Decimal(result["tax_total"])
