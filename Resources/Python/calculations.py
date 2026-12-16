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

TAX_SPLIT_POLICIES = {"equal_rate", "split_combined_residual"}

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


def _compute_cgst_sgst_from_base(
    taxable: Decimal,
    cgst_rate: Decimal,
    sgst_rate: Decimal,
    rounding_mode: str,
    split_policy: str,
) -> tuple[Decimal, Decimal, Decimal]:
    """Compute CGST, SGST, and combined tax deterministically without silent penny drift."""
    if split_policy == "equal_rate":
        cgst = _round(taxable * cgst_rate / Decimal("100"), rounding_mode, 2)
        sgst = _round(taxable * sgst_rate / Decimal("100"), rounding_mode, 2)
        return cgst, sgst, cgst + sgst
    combined = _round(taxable * (cgst_rate + sgst_rate) / Decimal("100"), rounding_mode, 2)
    cgst = _round(combined / Decimal("2"), rounding_mode, 2)
    sgst = _round(combined - cgst, rounding_mode, 2)
    return cgst, sgst, combined


def _tax_breakup_from_values(
    mode: str,
    total_tax: Decimal,
    cgst: Decimal | None = None,
    sgst: Decimal | None = None,
    rounding_mode: str = "half_up",
) -> dict:
    rounded_tax = _round(total_tax, rounding_mode, 2)
    if mode == "cgst_sgst":
        c = _round(cgst, rounding_mode, 2) if cgst is not None else _round(rounded_tax / Decimal("2"), rounding_mode, 2)
        s = _round(sgst, rounding_mode, 2) if sgst is not None else _round(rounded_tax - c, rounding_mode, 2)
        return {"cgst": str(c), "sgst": str(s), "total": str(_round(c + s, rounding_mode, 2))}
    if mode == "igst":
        return {"igst": str(rounded_tax), "total": str(rounded_tax)}
    if mode == "vat":
        return {"vat": str(rounded_tax), "total": str(rounded_tax)}
    return {"total": str(rounded_tax)}


def calculate_document(payload: dict) -> dict:
    """Calculate line items, taxes, multi-page summaries, and totals deterministically.

    payload = {
      "items": [{"description", "quantity", "unit_price", "discount_percent",
                 "discount_amount", "tax_rate", "cgst_rate?", "sgst_rate?", "page?"}],
      "tax_mode": "cgst_sgst" | "igst" | "vat" | "none",
      "rounding": "line" | "total",
      "rounding_mode": "half_up" | "half_even" | "down",
      "tax_split_policy": "equal_rate" | "split_combined_residual",
      "round_off": false,
      "round_to": 1,
      "currency": "INR",
      "expected_total": optional,
      "expected_subtotal": optional,
      "expected_tax_total": optional,
      "expected_cgst": optional,
      "expected_sgst": optional,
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

    split_policy = (payload.get("tax_split_policy") or "equal_rate").lower()
    if split_policy not in TAX_SPLIT_POLICIES:
        raise ValueError(f"Unsupported tax_split_policy: {split_policy!r}")

    round_off_enabled = bool(payload.get("round_off", False))
    currency = (payload.get("currency") or "INR").upper()

    lines = []
    subtotal_acc = Decimal("0")
    discount_acc = Decimal("0")
    tax_acc = Decimal("0")
    cgst_acc = Decimal("0")
    sgst_acc = Decimal("0")

    taxable_by_rate: dict[str, Decimal] = {}
    tax_by_rate_acc: dict[str, Decimal] = {}
    cgst_by_rate_acc: dict[str, Decimal] = {}
    sgst_by_rate_acc: dict[str, Decimal] = {}
    rate_splits: dict[str, tuple[Decimal, Decimal]] = {}

    page_subtotals: dict[str, Decimal] = {}
    page_tax_totals: dict[str, Decimal] = {}
    page_cgst_totals: dict[str, Decimal] = {}
    page_sgst_totals: dict[str, Decimal] = {}
    page_taxable_by_rate: dict[str, dict[str, Decimal]] = {}

    for index, item in enumerate(items, start=1):
        quantity = _to_decimal(item.get("quantity", 1))
        raw_unit_price = _to_decimal(item.get("unit_price", 0))
        if tax_mode == "none":
            rate = Decimal("0")
            cgst_rate = Decimal("0")
            sgst_rate = Decimal("0")
        elif item.get("cgst_rate") is not None or item.get("sgst_rate") is not None:
            cgst_rate = _to_decimal(item.get("cgst_rate", 0))
            sgst_rate = _to_decimal(item.get("sgst_rate", cgst_rate))
            rate = cgst_rate + sgst_rate
        else:
            rate = _to_decimal(item.get("tax_rate", 0))
            cgst_rate = rate / Decimal("2")
            sgst_rate = rate / Decimal("2")

        rate_key = format(rate.normalize(), "f") if rate != 0 else "0"
        rate_splits.setdefault(rate_key, (cgst_rate, sgst_rate))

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
            if tax_mode == "cgst_sgst":
                line_cgst, line_sgst, tax = _compute_cgst_sgst_from_base(
                    taxable, cgst_rate, sgst_rate, rounding_mode, split_policy
                )
            elif tax_mode == "none":
                line_cgst = Decimal("0.00")
                line_sgst = Decimal("0.00")
                tax = Decimal("0.00")
            else:
                line_cgst = Decimal("0.00")
                line_sgst = Decimal("0.00")
                tax = _round(taxable * rate / Decimal("100"), rounding_mode, 2)
            line_total = _round(taxable + tax, rounding_mode, 2)
            unit_price_display = str(unit_price)
        else:
            # Defer rounding until tax-rate / document aggregation step.
            gross = quantity * raw_unit_price
            if item.get("discount_amount") is not None:
                discount = _to_decimal(item["discount_amount"])
            elif item.get("discount_percent") is not None:
                discount = gross * _to_decimal(item["discount_percent"]) / Decimal("100")
            else:
                discount = Decimal("0")
            taxable = gross - discount
            if tax_mode == "cgst_sgst":
                line_cgst = taxable * cgst_rate / Decimal("100")
                line_sgst = taxable * sgst_rate / Decimal("100")
                tax = line_cgst + line_sgst
            elif tax_mode == "none":
                line_cgst = Decimal("0")
                line_sgst = Decimal("0")
                tax = Decimal("0")
            else:
                line_cgst = Decimal("0")
                line_sgst = Decimal("0")
                tax = taxable * rate / Decimal("100")
            line_total = taxable + tax
            unit_price_display = format(raw_unit_price.normalize(), "f") if raw_unit_price != 0 else "0.00"

        subtotal_acc += taxable
        discount_acc += discount
        tax_acc += tax
        cgst_acc += line_cgst
        sgst_acc += line_sgst

        taxable_by_rate[rate_key] = taxable_by_rate.get(rate_key, Decimal("0")) + taxable
        tax_by_rate_acc[rate_key] = tax_by_rate_acc.get(rate_key, Decimal("0")) + tax
        cgst_by_rate_acc[rate_key] = cgst_by_rate_acc.get(rate_key, Decimal("0")) + line_cgst
        sgst_by_rate_acc[rate_key] = sgst_by_rate_acc.get(rate_key, Decimal("0")) + line_sgst

        if item.get("page") is not None:
            page_key = str(int(item["page"]))
            page_subtotals[page_key] = page_subtotals.get(page_key, Decimal("0")) + taxable
            page_tax_totals[page_key] = page_tax_totals.get(page_key, Decimal("0")) + tax
            page_cgst_totals[page_key] = page_cgst_totals.get(page_key, Decimal("0")) + line_cgst
            page_sgst_totals[page_key] = page_sgst_totals.get(page_key, Decimal("0")) + line_sgst
            page_taxable_by_rate.setdefault(page_key, {})
            page_taxable_by_rate[page_key][rate_key] = page_taxable_by_rate[page_key].get(rate_key, Decimal("0")) + taxable

        line_breakup = _tax_breakup_from_values(
            tax_mode, tax, line_cgst, line_sgst, rounding_mode=rounding_mode
        )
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
            "tax_breakup": line_breakup,
        }
        if item.get("page") is not None:
            entry["page"] = int(item["page"])
        lines.append(entry)

    tax_by_rate: dict[str, dict] = {}
    bucket_tax_sum = Decimal("0.00")
    bucket_cgst_sum = Decimal("0.00")
    bucket_sgst_sum = Decimal("0.00")
    bucket_taxable_sum = Decimal("0.00")

    for rate_key in sorted(taxable_by_rate, key=Decimal):
        bucket_taxable = _round(taxable_by_rate[rate_key], rounding_mode, 2)
        bucket_taxable_sum += bucket_taxable
        c_rate, s_rate = rate_splits[rate_key]
        if rounding_scope == "total":
            if tax_mode == "cgst_sgst":
                b_cgst, b_sgst, b_tax = _compute_cgst_sgst_from_base(
                    taxable_by_rate[rate_key], c_rate, s_rate, rounding_mode, split_policy
                )
            elif tax_mode == "none":
                b_cgst, b_sgst, b_tax = Decimal("0.00"), Decimal("0.00"), Decimal("0.00")
            else:
                b_cgst, b_sgst = Decimal("0.00"), Decimal("0.00")
                b_tax = _round(taxable_by_rate[rate_key] * Decimal(rate_key) / Decimal("100"),
                               rounding_mode, 2)
        else:
            b_cgst = _round(cgst_by_rate_acc[rate_key], rounding_mode, 2)
            b_sgst = _round(sgst_by_rate_acc[rate_key], rounding_mode, 2)
            b_tax = _round(tax_by_rate_acc[rate_key], rounding_mode, 2)

        bucket_tax_sum += b_tax
        bucket_cgst_sum += b_cgst
        bucket_sgst_sum += b_sgst
        tax_by_rate[rate_key] = {
            "taxable": str(bucket_taxable),
            **_tax_breakup_from_values(tax_mode, b_tax, b_cgst, b_sgst, rounding_mode=rounding_mode),
        }

    if rounding_scope == "total":
        subtotal = _round(subtotal_acc, rounding_mode, 2)
        discount_total = _round(discount_acc, rounding_mode, 2)
        # In aggregate tax rounding, document tax totals equal the sum of rounded tax-rate buckets
        # so tax_by_rate, tax_breakup, and tax_total ALWAYS reconcile without silent penny drift.
        tax_total = bucket_tax_sum
        doc_cgst = bucket_cgst_sum
        doc_sgst = bucket_sgst_sum
    else:
        subtotal = _round(subtotal_acc, rounding_mode, 2)
        discount_total = _round(discount_acc, rounding_mode, 2)
        tax_total = _round(tax_acc, rounding_mode, 2)
        doc_cgst = _round(cgst_acc, rounding_mode, 2)
        doc_sgst = _round(sgst_acc, rounding_mode, 2)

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

    breakup = _tax_breakup_from_values(tax_mode, tax_total, doc_cgst, doc_sgst, rounding_mode=rounding_mode)
    system = payload.get("system")
    use_indian = (system == "indian") if system else (currency == "INR")
    fmt = (lambda v: format_indian(v, mode=rounding_mode)) if use_indian else (lambda v: format_international(v, mode=rounding_mode))
    breakup_formatted = {k: fmt(v) for k, v in breakup.items()}

    # Multi-page reconciliation summaries applying the same rounding policy consistently.
    rounded_page_subtotals: dict[str, str] = {}
    rounded_page_taxes: dict[str, str] = {}
    page_summaries: dict[str, dict] = {}
    for page_key in sorted(page_subtotals, key=int):
        p_sub = _round(page_subtotals[page_key], rounding_mode, 2)
        if rounding_scope == "total":
            p_tax = Decimal("0.00")
            p_cgst = Decimal("0.00")
            p_sgst = Decimal("0.00")
            for rk, p_raw_taxable in page_taxable_by_rate.get(page_key, {}).items():
                c_r, s_r = rate_splits[rk]
                if tax_mode == "cgst_sgst":
                    c_v, s_v, t_v = _compute_cgst_sgst_from_base(p_raw_taxable, c_r, s_r, rounding_mode, split_policy)
                elif tax_mode == "none":
                    c_v, s_v, t_v = Decimal("0.00"), Decimal("0.00"), Decimal("0.00")
                else:
                    c_v, s_v = Decimal("0.00"), Decimal("0.00")
                    t_v = _round(p_raw_taxable * Decimal(rk) / Decimal("100"), rounding_mode, 2)
                p_cgst += c_v
                p_sgst += s_v
                p_tax += t_v
        else:
            p_tax = _round(page_tax_totals[page_key], rounding_mode, 2)
            p_cgst = _round(page_cgst_totals[page_key], rounding_mode, 2)
            p_sgst = _round(page_sgst_totals[page_key], rounding_mode, 2)
        rounded_page_subtotals[page_key] = str(p_sub)
        rounded_page_taxes[page_key] = str(p_tax)
        page_summaries[page_key] = {
            "subtotal": str(p_sub),
            "subtotal_formatted": fmt(p_sub),
            "tax_total": str(p_tax),
            "tax_total_formatted": fmt(p_tax),
            "tax_breakup": _tax_breakup_from_values(tax_mode, p_tax, p_cgst, p_sgst, rounding_mode=rounding_mode),
            "total": str(_round(p_sub + p_tax, rounding_mode, 2)),
            "total_formatted": fmt(p_sub + p_tax),
        }

    # Explicit reconciliation invariants (never silently masked).
    reconciliation_issues: list[str] = []
    line_taxable_sum = sum((Decimal(ln["taxable"]) for ln in lines), Decimal("0.00"))
    line_tax_sum = sum((Decimal(ln["tax"]) for ln in lines), Decimal("0.00"))
    if rounding_scope == "line":
        if line_taxable_sum != subtotal:
            reconciliation_issues.append(f"Line taxable sum {line_taxable_sum} != subtotal {subtotal}")
        if line_tax_sum != tax_total:
            reconciliation_issues.append(f"Line tax sum {line_tax_sum} != tax_total {tax_total}")
    if bucket_tax_sum != tax_total:
        reconciliation_issues.append(f"Tax-by-rate sum {bucket_tax_sum} != tax_total {tax_total}")
    if tax_mode == "cgst_sgst":
        cgst_val = Decimal(breakup["cgst"])
        sgst_val = Decimal(breakup["sgst"])
        if cgst_val + sgst_val != tax_total:
            reconciliation_issues.append(f"CGST ({cgst_val}) + SGST ({sgst_val}) != tax_total ({tax_total})")
        equal_rates = all(c_r == s_r for c_r, s_r in rate_splits.values())
        if equal_rates and split_policy == "equal_rate" and cgst_val != sgst_val:
            reconciliation_issues.append(f"Equal CGST/SGST rates produced unequal amounts ({cgst_val} vs {sgst_val})")
        penny_drift = abs(cgst_val - sgst_val) if equal_rates else Decimal("0.00")
    else:
        penny_drift = Decimal("0.00")

    if _round(subtotal + tax_total + round_off, rounding_mode, 2) != grand_total:
        reconciliation_issues.append("subtotal + tax_total + round_off != grand_total")

    if page_subtotals and rounding_scope == "line":
        if sum((Decimal(v) for v in rounded_page_subtotals.values()), Decimal("0.00")) != subtotal:
            reconciliation_issues.append("Page subtotals do not sum to document subtotal")
        if sum((Decimal(v) for v in rounded_page_taxes.values()), Decimal("0.00")) != tax_total:
            reconciliation_issues.append("Page tax totals do not sum to document tax_total")

    grand_words = amount_in_words(grand_total, currency, system=system, mode=rounding_mode)
    tax_words = amount_in_words(tax_total, currency, system=system, mode=rounding_mode)

    result = {
        "currency": currency,
        "tax_mode": tax_mode,
        "rounding": rounding_scope,
        "rounding_mode": rounding_mode,
        "tax_split_policy": split_policy,
        "lines": lines,
        "subtotal": str(subtotal),
        "subtotal_formatted": fmt(subtotal),
        "discount_total": str(discount_total),
        "discount_total_formatted": fmt(discount_total),
        "tax_total": str(tax_total),
        "tax_total_formatted": fmt(tax_total),
        "tax_breakup": breakup,
        "tax_breakup_formatted": breakup_formatted,
        "tax_in_words": tax_words,
        "tax_by_rate": tax_by_rate,
        "round_off": str(round_off),
        "round_off_formatted": fmt(round_off),
        "grand_total": str(grand_total),
        "grand_total_formatted": fmt(grand_total),
        "amount_in_words": grand_words,
        "penny_drift_detected": penny_drift != Decimal("0.00"),
        "penny_drift_amount": str(penny_drift),
        "reconciliation_issues": reconciliation_issues,
        "reconciles": len(reconciliation_issues) == 0,
    }
    if page_subtotals:
        result["page_subtotals"] = rounded_page_subtotals
        result["page_tax_totals"] = rounded_page_taxes
        result["page_summaries"] = page_summaries

    expected_checks = [
        ("expected_total", grand_total),
        ("expected_subtotal", subtotal),
        ("expected_tax_total", tax_total),
    ]
    if tax_mode == "cgst_sgst":
        expected_checks.append(("expected_cgst", Decimal(breakup["cgst"])))
        expected_checks.append(("expected_sgst", Decimal(breakup["sgst"])))
    for field_name, actual_val in expected_checks:
        if payload.get(field_name) is not None:
            check = reconcile([actual_val], payload[field_name], mode=rounding_mode)
            if field_name == "expected_total":
                result["expected_reconciliation"] = check
            else:
                result[f"{field_name}_reconciliation"] = check
            if not check["matches"]:
                result["reconciles"] = False
                reconciliation_issues.append(
                    f"{field_name} mismatch: computed {actual_val}, expected {check['expected']}"
                )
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
