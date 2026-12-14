"""Deterministic financial calculations using Decimal arithmetic.

The AI never performs authoritative monetary arithmetic: it may describe the
structure, but every number that reaches a document is produced here.
"""

from __future__ import annotations

from decimal import Decimal, ROUND_HALF_UP, ROUND_HALF_EVEN, ROUND_DOWN, getcontext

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


def money(value) -> Decimal:
    """Convert a value to a 2-decimal Decimal (never float arithmetic)."""
    if isinstance(value, Decimal):
        decimal_value = value
    else:
        decimal_value = Decimal(str(value if value is not None else "0"))
    return decimal_value.quantize(Decimal("0.01"), rounding=ROUND_HALF_UP)


def _round(value: Decimal, mode: str = "half_up", places: int = 2) -> Decimal:
    quant = Decimal(1).scaleb(-places)
    return value.quantize(quant, rounding=ROUNDING_MODES.get(mode, ROUND_HALF_UP))


def format_indian(amount) -> str:
    """Format with Indian digit grouping, e.g. 130915.25 -> 1,30,915.25."""
    value = money(amount)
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


def format_international(amount) -> str:
    value = money(amount)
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
    "INR": (("rupee", "rupees"), ("paise", "paise"), "indian"),
    "USD": (("dollar", "dollars"), ("cent", "cents"), "international"),
    "EUR": (("euro", "euros"), ("cent", "cents"), "international"),
    "GBP": (("pound", "pounds"), ("penny", "pence"), "international"),
    "AED": (("dirham", "dirhams"), ("fils", "fils"), "international"),
}


def amount_in_words(amount, currency: str = "INR", system: str | None = None,
                    include_paise: bool = True) -> str:
    value = money(amount)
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


def calculate_document(payload: dict) -> dict:
    """Calculate line items, taxes and totals deterministically.

    payload = {
      "items": [{"description", "quantity", "unit_price", "discount_percent",
                 "discount_amount", "tax_rate"}],
      "tax_mode": "cgst_sgst" | "igst" | "none",
      "rounding": "line" | "total",
      "round_off": true,
      "currency": "INR"
    }
    """
    items = payload.get("items") or payload.get("lines") or []
    if not isinstance(items, list):
        raise ValueError("'items' must be a list")
    tax_mode = (payload.get("tax_mode") or "cgst_sgst").lower()
    rounding_scope = (payload.get("rounding") or "line").lower()
    round_off_enabled = bool(payload.get("round_off", False))
    currency = payload.get("currency", "INR")

    lines = []
    subtotal = Decimal("0")
    discount_total = Decimal("0")
    tax_total = Decimal("0")

    for index, item in enumerate(items, start=1):
        quantity = Decimal(str(item.get("quantity", 1)))
        unit_price = money(item.get("unit_price", 0))
        gross = money(quantity * unit_price)
        discount = Decimal("0")
        if item.get("discount_amount") is not None:
            discount = money(item["discount_amount"])
        elif item.get("discount_percent") is not None:
            discount = money(gross * Decimal(str(item["discount_percent"])) / Decimal("100"))
        taxable = _round(gross - discount, "half_up", 2)
        rate = Decimal(str(item.get("tax_rate", 0)))
        tax = _round(taxable * rate / Decimal("100"), "half_up", 2)
        if rounding_scope == "line":
            total = _round(taxable + tax, "half_up", 2)
        else:
            total = taxable + tax
        subtotal += taxable
        discount_total += discount
        tax_total += tax
        lines.append({
            "line": index,
            "description": item.get("description", f"Item {index}"),
            "quantity": str(quantity.normalize()),
            "unit_price": str(unit_price),
            "gross": str(gross),
            "discount": str(discount),
            "taxable": str(taxable),
            "tax_rate": str(rate.normalize()),
            "tax": str(tax),
            "total": str(_round(total, "half_up", 2)),
            "tax_breakup": _tax_breakup(tax, tax_mode),
        })

    subtotal = _round(subtotal, "half_up", 2)
    tax_total = _round(tax_total, "half_up", 2)
    grand_total_raw = _round(subtotal + tax_total, "half_up", 2)
    round_off = Decimal("0")
    grand_total = grand_total_raw
    if round_off_enabled:
        nearest = Decimal(str(payload.get("round_to", 1)))
        grand_total = (grand_total_raw / nearest).quantize(Decimal("1"), rounding=ROUND_HALF_UP) * nearest
        round_off = _round(grand_total - grand_total_raw, "half_up", 2)

    return {
        "currency": currency,
        "tax_mode": tax_mode,
        "rounding": rounding_scope,
        "lines": lines,
        "subtotal": str(subtotal),
        "discount_total": str(discount_total),
        "tax_total": str(tax_total),
        "tax_breakup": _tax_breakup(tax_total, tax_mode),
        "round_off": str(round_off),
        "grand_total": str(_round(grand_total, "half_up", 2)),
        "grand_total_formatted": format_indian(grand_total) if currency == "INR"
        else format_international(grand_total),
        "amount_in_words": amount_in_words(grand_total, currency),
        "reconciles": _round(subtotal + tax_total + round_off, "half_up", 2)
        == _round(grand_total, "half_up", 2),
    }


def _tax_breakup(tax: Decimal, mode: str) -> dict:
    if mode == "cgst_sgst":
        half = _round(tax / Decimal("2"), "half_up", 2)
        return {"cgst": str(half), "sgst": str(half), "total": str(tax)}
    if mode == "igst":
        return {"igst": str(tax), "total": str(tax)}
    return {"total": str(tax)}


def reconcile(values: list, expected) -> dict:
    total = sum((money(v) for v in values), Decimal("0"))
    difference = money(total - money(expected))
    return {
        "sum": str(money(total)),
        "expected": str(money(expected)),
        "difference": str(difference),
        "matches": difference == Decimal("0.00"),
    }
