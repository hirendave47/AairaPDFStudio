"""Deterministic financial calculations using Decimal arithmetic.

The AI never performs authoritative monetary arithmetic: it may describe the
structure, but every number that reaches a document is produced here.
"""

from __future__ import annotations

from decimal import Decimal, InvalidOperation, ROUND_DOWN, ROUND_HALF_EVEN, ROUND_HALF_UP, getcontext

getcontext().prec = 28

ROUNDING_MODES = {
    "half_up": ROUND_HALF_UP,
    "half_even": ROUND_HALF_EVEN,
    "down": ROUND_DOWN,
}

ONES = ["", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine",
        "ten", "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen",
        "seventeen", "eighteen", "nineteen"]
TENS = ["", "", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety"]


def _to_decimal(value, default: str = "0") -> Decimal:
    if isinstance(value, Decimal):
        return value
    if value is None:
        return Decimal(default)
    raw = str(value).strip().replace(",", "")
    if not raw:
        return Decimal(default)
    try:
        return Decimal(raw)
    except InvalidOperation as exc:
        raise ValueError(f"Invalid numeric value: {value!r}") from exc


def _resolve_rounding(mode: str = "half_up"):
    key = (mode or "half_up").lower()
    if key not in ROUNDING_MODES:
        raise ValueError(f"Unsupported rounding_mode {mode!r}; expected one of {sorted(ROUNDING_MODES)}")
    return ROUNDING_MODES[key]


def money(value, mode: str = "half_up") -> Decimal:
    """Convert a value to a 2-decimal Decimal using the requested rounding mode."""
    return _to_decimal(value).quantize(Decimal("0.01"), rounding=_resolve_rounding(mode))


def _round(value: Decimal, mode: str = "half_up", places: int = 2) -> Decimal:
    quant = Decimal(1).scaleb(-places)
    return value.quantize(quant, rounding=_resolve_rounding(mode))


def format_indian(amount, mode: str = "half_up") -> str:
    """Format with Indian digit grouping, e.g. 130915.25 -> 1,30,915.25."""
    value = money(amount, mode=mode)
    sign = "-" if value < 0 else ""
    integer, _, fraction = f"{abs(value):.2f}".partition(".")
    if len(integer) > 3:
        head, tail = integer[:-3], integer[-3:]
        groups = []
        while len(head) > 2:
            groups.insert(0, head[-2:])
            head = head[:-2]
        if head:
            groups.insert(0, head)
        integer = ",".join(groups + [tail])
    return f"{sign}{integer}.{fraction}"


def format_international(amount, mode: str = "half_up") -> str:
    value = money(amount, mode=mode)
    sign = "-" if value < 0 else ""
    integer, _, fraction = f"{abs(value):.2f}".partition(".")
    grouped = f"{int(integer):,}"
    return f"{sign}{grouped}.{fraction}"


def _two_digit_words(number: int) -> str:
    if number < 20:
        return ONES[number]
    tens, unit = divmod(number, 10)
    return TENS[tens] + (f"-{ONES[unit]}" if unit else "")


def _three_digit_words(number: int) -> str:
    hundreds, remainder = divmod(number, 100)
    parts = []
    if hundreds:
        parts.append(f"{ONES[hundreds]} hundred")
    if remainder:
        parts.append(_two_digit_words(remainder))
    return " ".join(parts)


def integer_to_words_indian(number: int) -> str:
    if number == 0:
        return "zero"
    units = [(10**7, "crore"), (10**5, "lakh"), (1000, "thousand")]
    parts = []
    remaining = number
    for divisor, label in units:
        count, remaining = divmod(remaining, divisor)
        if count:
            parts.append(f"{integer_to_words_indian(count)} {label}")
    if remaining:
        parts.append(_three_digit_words(remaining))
    return " ".join(part for part in parts if part).strip()


def integer_to_words_international(number: int) -> str:
    if number == 0:
        return "zero"
    units = [(10**9, "billion"), (10**6, "million"), (1000, "thousand")]
    parts = []
    remaining = number
    for divisor, label in units:
        count, remaining = divmod(remaining, divisor)
        if count:
            parts.append(f"{integer_to_words_international(count)} {label}")
    if remaining:
        parts.append(_three_digit_words(remaining))
    return " ".join(part for part in parts if part).strip()


CURRENCIES = {
    "INR": (("rupee", "rupees"), ("paisa", "paise"), "indian"),
    "USD": (("dollar", "dollars"), ("cent", "cents"), "international"),
    "EUR": (("euro", "euros"), ("cent", "cents"), "international"),
    "GBP": (("pound", "pounds"), ("penny", "pence"), "international"),
    "AED": (("dirham", "dirhams"), ("fils", "fils"), "international"),
}


def amount_in_words(amount, currency: str = "INR", system: str | None = None,
                    include_paise: bool = True, mode: str = "half_up") -> str:
    value = money(amount, mode=mode)
    negative = value < 0
    value = abs(value)
    integer = int(value)
    fraction = int((value - integer) * 100)
    (major_singular, major_plural), (minor_singular, minor_plural), default_system = \
        CURRENCIES.get(currency.upper(), (("unit", "units"), ("cent", "cents"),
                                          "international"))
    system = (system or default_system).lower()
    words = (integer_to_words_indian(integer) if system == "indian"
             else integer_to_words_international(integer))
    result = f"{words} {major_singular if integer == 1 else major_plural}"
    if include_paise and fraction:
        minor_words = (integer_to_words_indian(fraction) if system == "indian"
                       else integer_to_words_international(fraction))
        result += f" and {minor_words} {minor_singular if fraction == 1 else minor_plural}"
    result = " ".join(result.split())
    text = result[0].upper() + result[1:]
    if negative:
        text = f"Minus {text}"
    return f"{text} only"


def _tax_breakup(tax: Decimal, mode: str, rounding_mode: str = "half_up") -> dict:
    """Split a rounded tax total cleanly so components always sum to ``total``."""
    rounded_tax = _round(tax, rounding_mode, 2)
    if mode == "cgst_sgst":
        cgst = _round(rounded_tax / Decimal("2"), rounding_mode, 2)
        sgst = _round(rounded_tax - cgst, rounding_mode, 2)
        return {"cgst": str(cgst), "sgst": str(sgst), "total": str(rounded_tax)}
    if mode == "igst":
        return {"igst": str(rounded_tax), "total": str(rounded_tax)}
    if mode == "vat":
        return {"vat": str(rounded_tax), "total": str(rounded_tax)}
    return {"total": str(rounded_tax)}


def calculate_document(payload: dict) -> dict:
    """Calculate line items, taxes and totals deterministically.

    payload = {
      "items": [{"description", "quantity", "unit_price", "discount_percent",
                 "discount_amount", "tax_rate", "page"}],
      "tax_mode": "cgst_sgst" | "igst" | "vat" | "none",
      "rounding": "line" | "total",
      "rounding_mode": "half_up" | "half_even" | "down",
      "round_off": false,
      "round_to": 1,
      "currency": "INR",
      "expected_total": optional
    }
    """
    items = payload.get("items") or payload.get("lines") or []
    if not isinstance(items, list):
        raise ValueError("'items' must be a list")

    tax_mode = (payload.get("tax_mode") or "cgst_sgst").lower()
    if tax_mode not in ("cgst_sgst", "igst", "vat", "none"):
        raise ValueError(f"Unsupported tax_mode: {tax_mode!r}")

    rounding_scope = (payload.get("rounding") or "line").lower()
    if rounding_scope not in ("line", "total"):
        raise ValueError(f"Unsupported rounding scope: {rounding_scope!r}")

    rounding_mode = (payload.get("rounding_mode") or "half_up").lower()
    rounding_const = _resolve_rounding(rounding_mode)

    round_off_enabled = bool(payload.get("round_off", False))
    currency = (payload.get("currency") or "INR").upper()

    lines = []
    subtotal_acc = Decimal("0")
    discount_acc = Decimal("0")
    tax_acc = Decimal("0")
    taxable_by_rate: dict[str, Decimal] = {}
    tax_by_rate_acc: dict[str, Decimal] = {}
    page_subtotals: dict[str, Decimal] = {}

    for index, item in enumerate(items, start=1):
        quantity = _to_decimal(item.get("quantity", 1))
        raw_unit_price = _to_decimal(item.get("unit_price", 0))
        rate = Decimal("0") if tax_mode == "none" else _to_decimal(item.get("tax_rate", 0))
        rate_key = format(rate.normalize(), "f") if rate != 0 else "0"

        if rounding_scope == "line":
            unit_price = _round(raw_unit_price, rounding_mode, 2)
            gross = _round(quantity * unit_price, rounding_mode, 2)
            if item.get("discount_amount") is not None:
                discount = _round(_to_decimal(item["discount_amount"]), rounding_mode, 2)
            elif item.get("discount_percent") is not None:
                discount = _round(gross * _to_decimal(item["discount_percent"]) / Decimal("100"),
                                  rounding_mode, 2)
            else:
                discount = Decimal("0.00")
            taxable = _round(gross - discount, rounding_mode, 2)
            tax = _round(taxable * rate / Decimal("100"), rounding_mode, 2)
            line_total = _round(taxable + tax, rounding_mode, 2)
            unit_price_display = str(unit_price)
        else:
            # Defer 2-decimal rounding until the document/rate aggregation step.
            gross = quantity * raw_unit_price
            if item.get("discount_amount") is not None:
                discount = _to_decimal(item["discount_amount"])
            elif item.get("discount_percent") is not None:
                discount = gross * _to_decimal(item["discount_percent"]) / Decimal("100")
            else:
                discount = Decimal("0")
            taxable = gross - discount
            tax = taxable * rate / Decimal("100")
            line_total = taxable + tax
            unit_price_display = format(raw_unit_price.normalize(), "f") if raw_unit_price != 0 else "0.00"

        subtotal_acc += taxable
        discount_acc += discount
        tax_acc += tax
        taxable_by_rate[rate_key] = taxable_by_rate.get(rate_key, Decimal("0")) + taxable
        tax_by_rate_acc[rate_key] = tax_by_rate_acc.get(rate_key, Decimal("0")) + tax

        if item.get("page") is not None:
            page_key = str(item["page"])
            page_subtotals[page_key] = page_subtotals.get(page_key, Decimal("0")) + taxable

        entry = {
            "line": index,
            "description": item.get("description", f"Item {index}"),
            "quantity": format(quantity.normalize(), "f") if quantity != 0 else "0",
            "unit_price": unit_price_display,
            "gross": str(_round(gross, rounding_mode, 2)),
            "discount": str(_round(discount, rounding_mode, 2)),
            "taxable": str(_round(taxable, rounding_mode, 2)),
            "tax_rate": rate_key,
            "tax": str(_round(tax, rounding_mode, 2)),
            "total": str(_round(line_total, rounding_mode, 2)),
            "tax_breakup": _tax_breakup(tax, tax_mode, rounding_mode),
        }
        if item.get("page") is not None:
            entry["page"] = int(item["page"])
        lines.append(entry)

    subtotal = _round(subtotal_acc, rounding_mode, 2)
    discount_total = _round(discount_acc, rounding_mode, 2)
    tax_by_rate = {}
    for rate_key in sorted(taxable_by_rate, key=Decimal):
        bucket_taxable = _round(taxable_by_rate[rate_key], rounding_mode, 2)
        if rounding_scope == "total":
            bucket_tax = _round(taxable_by_rate[rate_key] * Decimal(rate_key) / Decimal("100"),
                                rounding_mode, 2)
        else:
            bucket_tax = _round(tax_by_rate_acc[rate_key], rounding_mode, 2)
        tax_by_rate[rate_key] = {
            "taxable": str(bucket_taxable),
            **_tax_breakup(bucket_tax, tax_mode, rounding_mode),
        }

    tax_total = _round(tax_acc, rounding_mode, 2)
    grand_total_raw = _round(subtotal + tax_total, rounding_mode, 2)
    round_off = Decimal("0.00")
    grand_total = grand_total_raw
    if round_off_enabled:
        nearest = _to_decimal(payload.get("round_to", 1))
        if nearest <= 0:
            raise ValueError("'round_to' must be positive")
        grand_total = _round((grand_total_raw / nearest).quantize(Decimal("1"), rounding=rounding_const) * nearest,
                             rounding_mode, 2)
        round_off = _round(grand_total - grand_total_raw, rounding_mode, 2)

    breakup = _tax_breakup(tax_total, tax_mode, rounding_mode)
    system = payload.get("system")
    use_indian = (system == "indian") if system else (currency == "INR")
    fmt = (lambda v: format_indian(v, mode=rounding_mode)) if use_indian else (lambda v: format_international(v, mode=rounding_mode))
    breakup_formatted = {k: fmt(v) for k, v in breakup.items()}

    result = {
        "currency": currency,
        "tax_mode": tax_mode,
        "rounding": rounding_scope,
        "rounding_mode": rounding_mode,
        "lines": lines,
        "subtotal": str(subtotal),
        "subtotal_formatted": fmt(subtotal),
        "discount_total": str(discount_total),
        "discount_total_formatted": fmt(discount_total),
        "tax_total": str(tax_total),
        "tax_total_formatted": fmt(tax_total),
        "tax_breakup": breakup,
        "tax_breakup_formatted": breakup_formatted,
        "tax_in_words": amount_in_words(tax_total, currency, system=system, mode=rounding_mode),
        "tax_by_rate": tax_by_rate,
        "round_off": str(round_off),
        "round_off_formatted": fmt(round_off),
        "grand_total": str(grand_total),
        "grand_total_formatted": fmt(grand_total),
        "amount_in_words": amount_in_words(grand_total, currency, system=system, mode=rounding_mode),
        "reconciles": _round(subtotal + tax_total + round_off, rounding_mode, 2) == grand_total,
    }
    if page_subtotals:
        rounded_pages = {k: str(_round(v, rounding_mode, 2)) for k, v in sorted(page_subtotals.items(), key=lambda kv: int(kv[0]))}
        result["page_subtotals"] = rounded_pages
    if payload.get("expected_total") is not None:
        check = reconcile([grand_total], payload["expected_total"], mode=rounding_mode)
        result["expected_reconciliation"] = check
        result["reconciles"] = result["reconciles"] and check["matches"]
    return result


def reconcile(values: list, expected, mode: str = "half_up") -> dict:
    total = sum((_to_decimal(v) for v in values), Decimal("0"))
    rounded_total = money(total, mode=mode)
    rounded_expected = money(expected, mode=mode)
    difference = _round(rounded_total - rounded_expected, mode, 2)
    return {
        "sum": str(rounded_total),
        "expected": str(rounded_expected),
        "difference": str(difference),
        "matches": difference == Decimal("0.00"),
    }


def reconcile_pages(page_totals: dict[int | str, str | int | float | Decimal], expected,
                    mode: str = "half_up") -> dict:
    """Verify that per-page subtotals sum cleanly to a document expected total."""
    summary = reconcile(list(page_totals.values()), expected, mode=mode)
    summary["pages"] = {str(k): str(money(v, mode=mode)) for k, v in page_totals.items()}
    return summary
