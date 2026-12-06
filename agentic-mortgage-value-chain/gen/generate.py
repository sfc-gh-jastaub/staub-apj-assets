#!/usr/bin/env python3
"""
Generate the 8-fixture pool for the agentic mortgage workflow demo (WI-2, spec R13).

Each fixture is one mortgage application with three documents:
    payslip.pdf            -> employer, employee, gross annual income
    bank_statement.pdf     -> account holder, closing balance
    contract_of_sale.pdf   -> property address, purchase price

The pool is engineered so that all four router branches (spec R7) are reachable:

    f01-f03  CLEAN              declared income agrees with the payslip (<5% variance)
    f04-f06  FLAGGED            declared income overstated vs the payslip (>5% variance)
    f07      INCOMPLETE         contract_of_sale is absent entirely
    f08      EXTRACTION_FAILED  all three documents present, but the payslip is a
                               valid PDF containing no income figures at all

Note on f08: the document is deliberately *valid but empty of the required fields*
rather than corrupt. A corrupt file makes AI_PARSE_DOCUMENT raise, which is a
different code path; we want the extraction-returns-null path, because that is what
the router branch is defined on. Determinism matters more here than realism.

Writes:  fixtures/fNN/*.pdf   and   fixtures/manifest.json
Usage:   .venv/bin/python gen/generate.py
"""

from __future__ import annotations

import json
from dataclasses import dataclass, asdict, field
from pathlib import Path

from reportlab.lib.pagesizes import A4
from reportlab.lib.units import mm
from reportlab.pdfgen import canvas

ROOT = Path(__file__).resolve().parent.parent
FIXTURE_DIR = ROOT / "fixtures"

# Variance threshold used by the scoring view (spec R4). Kept here only so the
# generated data sits unambiguously on one side of it or the other; the SQL owns
# the authoritative value.
VARIANCE_THRESHOLD = 0.05


@dataclass
class Fixture:
    fixture_id: str
    applicant_name: str
    employer: str
    property_address: str
    # Declared on the application form.
    declared_annual_income: int
    declared_purchase_price: int
    # What the payslip actually evidences. None => the payslip carries no figure.
    payslip_annual_income: int | None
    closing_balance: int
    expected_outcome: str
    # Which document types to emit. f07 omits the contract of sale.
    documents: list[str] = field(
        default_factory=lambda: ["payslip", "bank_statement", "contract_of_sale"]
    )

    @property
    def variance(self) -> float | None:
        if self.payslip_annual_income is None:
            return None
        return abs(self.declared_annual_income - self.payslip_annual_income) / self.declared_annual_income


FIXTURES: list[Fixture] = [
    # ---- CLEAN: payslip agrees with the declared figure -----------------------
    Fixture("f01", "Priya Sharma", "Meridian Health Group",
            "14 Rosebank Avenue, Hawthorn VIC 3122",
            148000, 840000, 148000, 62400, "CLEAN"),
    Fixture("f02", "Daniel Okafor", "Trellis Logistics Pty Ltd",
            "8/221 Beaumont Street, Newcastle NSW 2300",
            96000, 610000, 95200, 28750, "CLEAN"),
    Fixture("f03", "Mei-Ling Chen", "Aurora Software Australia",
            "52 Kingsford Terrace, Indooroopilly QLD 4068",
            212000, 1150000, 212000, 143900, "CLEAN"),

    # ---- FLAGGED: declared income materially overstated ----------------------
    # f04 ~-19%: the classic overstated-income case.
    Fixture("f04", "Ravi & Anjali Patel", "Northbridge Freight",
            "3 Cavendish Close, Craigieburn VIC 3064",
            148000, 780000, 120620, 9400, "FLAGGED"),
    # f05 ~-12%: bonus-heavy income declared at gross.
    Fixture("f05", "Sophie Marchetti", "Halcyon Retail Group",
            "17 Ellesmere Road, Prospect SA 5082",
            104000, 545000, 91500, 15200, "FLAGGED"),
    # f06 ~-8%: just over the threshold, deliberately marginal.
    Fixture("f06", "Thomas Nguyen", "Vale Engineering Services",
            "91 Marmion Street, Fremantle WA 6160",
            132000, 690000, 121000, 41300, "FLAGGED"),

    # ---- INCOMPLETE: a required document type is absent ---------------------
    Fixture("f07", "Grace Adeyemi", "Sentinel Insurance Australia",
            "6 Lachlan Grove, Coburg VIC 3058",
            118000, 655000, 118000, 33800, "INCOMPLETE",
            documents=["payslip", "bank_statement"]),

    # ---- EXTRACTION_FAILED: all docs present, payslip carries no figures ----
    Fixture("f08", "Hamish Kowalski", "Bright Harbour Trading",
            "28 Tannock Street, Balwyn North VIC 3104",
            175000, 925000, None, 57600, "EXTRACTION_FAILED"),
]


# -----------------------------------------------------------------------------
# PDF helpers
# -----------------------------------------------------------------------------

def _header(c: canvas.Canvas, title: str, subtitle: str = "") -> float:
    """Draw a document header. Returns the y cursor below it."""
    y = 275 * mm
    c.setFont("Helvetica-Bold", 15)
    c.drawString(22 * mm, y, title)
    if subtitle:
        y -= 7 * mm
        c.setFont("Helvetica", 9.5)
        c.drawString(22 * mm, y, subtitle)
    y -= 5 * mm
    c.setLineWidth(0.7)
    c.line(22 * mm, y, 188 * mm, y)
    return y - 10 * mm


def _row(c: canvas.Canvas, y: float, label: str, value: str,
         bold: bool = False) -> float:
    c.setFont("Helvetica", 10)
    c.drawString(24 * mm, y, label)
    c.setFont("Helvetica-Bold" if bold else "Helvetica", 10)
    c.drawRightString(186 * mm, y, value)
    return y - 6.5 * mm


def _money(n: float) -> str:
    return f"${n:,.2f}"


def _footer(c: canvas.Canvas, note: str) -> None:
    c.setFont("Helvetica-Oblique", 7.5)
    c.setFillGray(0.45)
    c.drawString(22 * mm, 14 * mm, note)
    c.setFillGray(0)


SYNTHETIC_NOTE = ("SYNTHETIC DOCUMENT - generated for a Snowflake demonstration. "
                  "Not a real financial record. No real person or property is depicted.")


def make_payslip(f: Fixture, path: Path) -> None:
    c = canvas.Canvas(str(path), pagesize=A4)

    if f.payslip_annual_income is None:
        # f08: a structurally valid payslip-shaped PDF with NO income figures.
        # This drives AI_EXTRACT to return nulls for the required fields, which is
        # what the EXTRACTION_FAILED branch is defined on (spec R7).
        y = _header(c, "PAYSLIP", "Document recovered from archive - partial scan")
        c.setFont("Helvetica", 10)
        c.drawString(24 * mm, y, "This page was produced by a failed scanner batch.")
        y -= 7 * mm
        c.drawString(24 * mm, y, "Payroll detail did not transfer.")
        y -= 14 * mm
        # Deliberate visual noise, no numbers that resemble income.
        c.setFillGray(0.85)
        for i in range(9):
            c.rect(24 * mm, y - (i * 7 * mm), (60 + (i * 9) % 70) * mm, 4 * mm,
                   stroke=0, fill=1)
        c.setFillGray(0)
        _footer(c, SYNTHETIC_NOTE)
        c.showPage()
        c.save()
        return

    monthly_gross = f.payslip_annual_income / 12
    tax = monthly_gross * 0.29
    superann = monthly_gross * 0.115

    y = _header(c, f.employer, "Employee payslip - monthly pay cycle")
    y = _row(c, y, "Employee", f.applicant_name)
    y = _row(c, y, "Employee number", f"E{abs(hash(f.fixture_id)) % 90000 + 10000}")
    y = _row(c, y, "Pay period", "01 Jul 2026 - 31 Jul 2026")
    y = _row(c, y, "Payment date", "31 Jul 2026")
    y -= 4 * mm

    c.setFont("Helvetica-Bold", 10.5)
    c.drawString(24 * mm, y, "Earnings")
    y -= 7 * mm
    y = _row(c, y, "Base salary (monthly gross)", _money(monthly_gross))
    y = _row(c, y, "Gross annual salary", _money(f.payslip_annual_income), bold=True)
    y -= 4 * mm

    c.setFont("Helvetica-Bold", 10.5)
    c.drawString(24 * mm, y, "Deductions")
    y -= 7 * mm
    y = _row(c, y, "PAYG withholding", "-" + _money(tax))
    y = _row(c, y, "Superannuation guarantee (11.5%)", _money(superann))
    y -= 4 * mm
    y = _row(c, y, "Net pay this period", _money(monthly_gross - tax), bold=True)

    _footer(c, SYNTHETIC_NOTE)
    c.showPage()
    c.save()


def make_bank_statement(f: Fixture, path: Path) -> None:
    c = canvas.Canvas(str(path), pagesize=A4)
    y = _header(c, "Cascade Mutual Bank", "Everyday Account - statement of transactions")
    y = _row(c, y, "Account holder", f.applicant_name)
    y = _row(c, y, "BSB / Account", f"063-{abs(hash(f.fixture_id)) % 900 + 100}  /  "
                                   f"{abs(hash(f.applicant_name)) % 9000000 + 1000000}")
    y = _row(c, y, "Statement period", "01 May 2026 - 31 Jul 2026")
    y -= 6 * mm

    monthly_net = (f.payslip_annual_income or f.declared_annual_income) / 12 * 0.71
    txns = [
        ("02 Jul 2026", "Salary credit - " + f.employer, monthly_net),
        ("03 Jul 2026", "Direct debit - Meridian Home Insurance", -186.40),
        ("07 Jul 2026", "EFTPOS - Coles Supermarkets", -242.15),
        ("11 Jul 2026", "Transfer to savings", -1200.00),
        ("15 Jul 2026", "Utilities - Origin Energy", -318.72),
        ("19 Jul 2026", "EFTPOS - Woolworths Metro", -167.90),
        ("24 Jul 2026", "Rent payment", -2180.00),
        ("31 Jul 2026", "Interest paid", 4.11),
    ]

    c.setFont("Helvetica-Bold", 9)
    c.drawString(24 * mm, y, "Date")
    c.drawString(52 * mm, y, "Description")
    c.drawRightString(186 * mm, y, "Amount")
    y -= 6 * mm
    c.setFont("Helvetica", 9)
    for date, desc, amt in txns:
        c.drawString(24 * mm, y, date)
        c.drawString(52 * mm, y, desc)
        c.drawRightString(186 * mm, y, _money(amt))
        y -= 5.6 * mm

    y -= 4 * mm
    c.line(120 * mm, y + 2 * mm, 186 * mm, y + 2 * mm)
    y = _row(c, y, "Closing balance", _money(f.closing_balance), bold=True)

    _footer(c, SYNTHETIC_NOTE)
    c.showPage()
    c.save()


def make_contract_of_sale(f: Fixture, path: Path) -> None:
    c = canvas.Canvas(str(path), pagesize=A4)
    y = _header(c, "CONTRACT OF SALE OF LAND",
                "Prepared under the Sale of Land Act - synthetic specimen")
    y = _row(c, y, "Purchaser", f.applicant_name)
    y = _row(c, y, "Vendor", "R. & M. Whitcombe")
    y -= 3 * mm
    c.setFont("Helvetica-Bold", 10.5)
    c.drawString(24 * mm, y, "Property")
    y -= 7 * mm
    c.setFont("Helvetica", 10)
    c.drawString(24 * mm, y, f.property_address)
    y -= 10 * mm

    deposit = f.declared_purchase_price * 0.10
    y = _row(c, y, "Purchase price", _money(f.declared_purchase_price), bold=True)
    y = _row(c, y, "Deposit payable (10%)", _money(deposit))
    y = _row(c, y, "Balance due at settlement",
             _money(f.declared_purchase_price - deposit))
    y = _row(c, y, "Settlement period", "60 days from day of sale")
    y -= 12 * mm

    c.setFont("Helvetica", 9.5)
    c.drawString(24 * mm, y, "Signed by the purchaser: ...............................")
    y -= 9 * mm
    c.drawString(24 * mm, y, "Signed by the vendor:    ...............................")

    _footer(c, SYNTHETIC_NOTE)
    c.showPage()
    c.save()


BUILDERS = {
    "payslip": make_payslip,
    "bank_statement": make_bank_statement,
    "contract_of_sale": make_contract_of_sale,
}


def _sql_str(v: str) -> str:
    return "'" + v.replace("'", "''") + "'"


def emit_fixture_sql(fixtures: list[Fixture], path: Path) -> None:
    """Emit sql/02_fixtures.sql from the same data that produced the PDFs.

    Generated rather than hand-written so the FIXTURE table cannot drift from the
    documents on disk — the declared figures in the table are what the scoring view
    compares the extracted figures against, so a mismatch would silently corrupt
    every variance calculation.
    """
    rows = []
    for f in fixtures:
        rows.append(
            "  (" + ", ".join([
                _sql_str(f.fixture_id),
                _sql_str(f.applicant_name),
                _sql_str(f.employer),
                _sql_str(f.property_address),
                str(f.declared_annual_income),
                str(f.declared_purchase_price),
                str(len(f.documents)),
                _sql_str(",".join(f.documents)),
                _sql_str(f.expected_outcome),
                "'AVAILABLE'",
            ]) + ")"
        )

    body = ",\n".join(rows)
    path.write_text(f"""\
-- =============================================================================
-- 02_fixtures.sql — the fixture pool (spec R13)
--
-- GENERATED FILE. Do not edit by hand.
-- Produced by gen/generate.py alongside the fixture PDFs, so that the declared
-- figures here cannot drift from the documents on disk. The scoring view compares
-- DECLARED_ANNUAL_INCOME against the income extracted from payslip.pdf; if these
-- two sources disagreed for the wrong reason, every variance would be wrong and
-- the router would misclassify silently.
--
-- Regenerate with:  .venv/bin/python gen/generate.py
-- =============================================================================

USE DATABASE MORTGAGE_DEMO;
USE SCHEMA CORE;

CREATE OR REPLACE TABLE FIXTURE (
  FIXTURE_ID              STRING       NOT NULL PRIMARY KEY,
  APPLICANT_NAME          STRING       NOT NULL,
  EMPLOYER                STRING       NOT NULL,
  PROPERTY_ADDRESS        STRING       NOT NULL,
  -- Declared on the application form. Compared against extracted values (spec R4).
  DECLARED_ANNUAL_INCOME  NUMBER       NOT NULL,
  DECLARED_PURCHASE_PRICE NUMBER       NOT NULL,
  -- How many document types this fixture ships. 3 = complete; 2 = INCOMPLETE.
  DOCUMENT_COUNT          NUMBER       NOT NULL,
  DOCUMENT_TYPES          STRING       NOT NULL,
  -- The branch this fixture is built to exercise (spec R7). Used by the
  -- acceptance tests to assert the router landed where it should.
  EXPECTED_OUTCOME        STRING       NOT NULL,
  -- AVAILABLE -> CLAIMED -> USED, returned to AVAILABLE by revert_run (spec R13).
  STATUS                  STRING       NOT NULL DEFAULT 'AVAILABLE',
  CLAIMED_BY_RUN_ID       STRING,
  CONSTRAINT CHK_FIXTURE_STATUS CHECK (STATUS IN ('AVAILABLE', 'CLAIMED', 'USED')),
  CONSTRAINT CHK_FIXTURE_OUTCOME CHECK (
    EXPECTED_OUTCOME IN ('CLEAN', 'FLAGGED', 'INCOMPLETE', 'EXTRACTION_FAILED')
  )
)
COMMENT = 'Fixture pool. Generated by gen/generate.py — do not hand-edit.';

INSERT INTO FIXTURE
  (FIXTURE_ID, APPLICANT_NAME, EMPLOYER, PROPERTY_ADDRESS,
   DECLARED_ANNUAL_INCOME, DECLARED_PURCHASE_PRICE,
   DOCUMENT_COUNT, DOCUMENT_TYPES, EXPECTED_OUTCOME, STATUS)
VALUES
{body};

-- The pool is useless if it does not cover all four router branches.
SELECT
  EXPECTED_OUTCOME,
  COUNT(*) AS fixtures
FROM FIXTURE
GROUP BY EXPECTED_OUTCOME
ORDER BY EXPECTED_OUTCOME;
""")


def main() -> None:
    FIXTURE_DIR.mkdir(parents=True, exist_ok=True)
    manifest = []

    for f in FIXTURES:
        out = FIXTURE_DIR / f.fixture_id
        out.mkdir(parents=True, exist_ok=True)

        # Clear any previous run so the pool is reproducible.
        for stale in out.glob("*.pdf"):
            stale.unlink()

        for doc in f.documents:
            BUILDERS[doc](f, out / f"{doc}.pdf")

        rec = asdict(f)
        rec["variance"] = round(f.variance, 4) if f.variance is not None else None
        rec["variance_exceeds_threshold"] = (
            None if f.variance is None else f.variance > VARIANCE_THRESHOLD
        )
        rec["document_count"] = len(f.documents)
        manifest.append(rec)

        var = "n/a" if f.variance is None else f"{f.variance:+.1%}"
        print(f"  {f.fixture_id}  {f.expected_outcome:<18} "
              f"docs={len(f.documents)}  variance={var:>7}  {f.applicant_name}")

    (FIXTURE_DIR / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")

    # Sanity checks: the pool is useless if it does not actually cover the branches.
    outcomes = {f.expected_outcome for f in FIXTURES}
    assert outcomes == {"CLEAN", "FLAGGED", "INCOMPLETE", "EXTRACTION_FAILED"}, outcomes
    for f in FIXTURES:
        if f.expected_outcome == "CLEAN":
            assert f.variance is not None and f.variance <= VARIANCE_THRESHOLD, f.fixture_id
        if f.expected_outcome == "FLAGGED":
            assert f.variance is not None and f.variance > VARIANCE_THRESHOLD, f.fixture_id
        if f.expected_outcome == "INCOMPLETE":
            assert "contract_of_sale" not in f.documents, f.fixture_id
        if f.expected_outcome == "EXTRACTION_FAILED":
            assert f.payslip_annual_income is None, f.fixture_id
            assert len(f.documents) == 3, f.fixture_id  # present but unreadable

    print(f"\n{len(FIXTURES)} fixtures written to {FIXTURE_DIR}")
    print("All four router branches covered.")

    sql_path = ROOT / "sql" / "02_fixtures.sql"
    emit_fixture_sql(FIXTURES, sql_path)
    print(f"Seed SQL written to {sql_path.relative_to(ROOT)}")


if __name__ == "__main__":
    main()
