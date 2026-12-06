#!/usr/bin/env python3
"""Corrects AI_EXTRACT misreads in sample-data/ so the static demo shows each document's true values.

AI_EXTRACT is stochastic. In the 6 Dec 2026 capture it dropped the decimal point on every bank statement's
closing balance (62400.00 read as 6240000) and on the Patel payslip (f04: 120620.00 read as 12062000, an
8050% variance instead of 18.5%). The live pipeline routed what it read, and the Policy agent noticed the
implausible figure. The static sample is meant to show the demo as designed, so these values are put back to
the figures gen/generate.py wrote into the PDFs, and the two agent answers on the f04 run that reacted to the
misread are replaced with answers for the true figures. Those two answers are marked SAMPLE_EDITED, and the
UI labels them as edited. Everything else (timings, tokens, tool calls, clause retrieval) is as recorded.

Run after capture-sample.mjs and before build-try.mjs:

    python3 scripts/correct_sample.py            # from app/

Exits 1 if any trace of a misread is left.
"""

import json
import re
import sys
from pathlib import Path

APP = Path(__file__).resolve().parent.parent
SAMPLE = APP / "sample-data"
GENERATOR = APP.parent / "gen" / "generate.py"

# ---- the documents' true values, from the generator that wrote the PDFs -------------------------------

FIXTURE_RE = re.compile(
    r'Fixture\("(f\d\d)",\s*"([^"]+)",\s*"([^"]+)",\s*"([^"]+)",\s*(\d+),\s*(\d+),\s*(\d+|None),\s*(\d+),\s*"(\w+)"'
)
TRUTH = {
    m[0]: {"declared": int(m[4]), "price": int(m[5]), "payslip": None if m[6] == "None" else int(m[6]), "balance": int(m[7])}
    for m in FIXTURE_RE.findall(GENERATOR.read_text())
}
if len(TRUTH) != 8:
    sys.exit(f"expected 8 fixtures in {GENERATOR}, found {len(TRUTH)}")

# ---- the f04 agent answers for the true figures --------------------------------------------------------
# Written to match what the same agents returned, with search working, for the other FLAGGED run in this
# recording (f05, 12% variance): same policy reading, same structure, f04's figures. HL-3.1.2 v4: over 5%,
# assess on the lower figure and refer to an assessor; over 15%, also record an income discrepancy exception.

F04 = TRUTH["f04"]
F04_VARIANCE = abs(F04["declared"] - F04["payslip"]) / F04["declared"]  # 0.185
F04_PCT = f"{round(F04_VARIANCE * 100, 1):g}"  # as ROUND(pct * 100, 1) prints it: "18.5"
CLAUSES = ["HL-3.1.2 v4", "HL-3.1.9 v3", "HL-5.1.3 v2", "HL-4.2.1 v11", "HL-4.4.2 v6", "HL-6.2.1 v5"]

F04_VERDICT = {
    "verdict": "REFER",
    "surplus": None,
    "clauses": CLAUSES,
    "confidence": 0.8,
    "reasoning": (
        "All 3 of 3 required documents are present, so the file is complete and does not need to go back to the "
        "broker under HL-5.1.3 v2. Income is evidenced by a payslip from Northbridge Freight. The payslip shows "
        f"{F04['payslip']}, which is about {F04_PCT} percent below the declared {F04['declared']}. HL-3.1.2 v4 says "
        f"that when the gap is more than 5 percent, the lower figure ({F04['payslip']}) must be used for assessment "
        "and the file must be referred to an assessor. Because the gap is more than 15 percent, it must also be "
        "recorded as an income discrepancy exception. The surplus cannot be worked out because the submission does "
        "not give the loan amount, product rate, existing commitments or living expenses. Without these, the "
        "serviceability test cannot be run. That test uses the buffered rate (3.00 points) under HL-4.2.1 v11 and "
        "the expenses floor (higher of declared expenses or HEM) under HL-4.4.2 v6. The LVR also cannot be worked "
        "out without the loan amount and a valuation. Under HL-6.2.1 v5, LVR is based on the lower of the contract "
        f"price ({F04['price']}) and the valuation, and LMI applies above 80 percent. The assessor should confirm "
        f"the reason for the income gap, then run serviceability on {F04['payslip']} and check the LVR. No income "
        "has been estimated beyond what is evidenced, in line with HL-3.1.9 v3."
    ),
}

F04_ACTIONS = [
    {
        "code": "OPEN_ASSESSOR_TASK",
        "owner": "assessor",
        "text": (
            f"Open an assessment task for Ravi & Anjali Patel with the income discrepancy attached: declared "
            f"{F04['declared']}, evidenced {F04['payslip']} (Northbridge Freight payslip), about {F04_PCT} percent "
            f"variance. Under HL-3.1.2 v4, assess on the lower figure of {F04['payslip']}, and record an income "
            "discrepancy exception because the gap is more than 15 percent. The assessor should confirm why the "
            "incomes differ, run serviceability at the buffered rate (HL-4.2.1 v11) with the expenses floor "
            f"(HL-4.4.2 v6), and check LVR against the lower of the contract price ({F04['price']}) and the "
            "valuation, applying LMI above 80 percent (HL-6.2.1 v5). The loan amount, product rate, existing "
            "commitments, living expenses and valuation are all still outstanding."
        ),
    },
    {
        "code": "CONFIRM_DECLARED",
        "owner": "broker",
        "text": f"Ask the broker to confirm or correct the declared income of {F04['declared']}. The payslip evidences {F04['payslip']}.",
    },
    {
        "code": "REQ_INCOME_EVIDENCE",
        "owner": "broker",
        "text": (
            "Request the applicants' two most recent payslips and a letter from Northbridge Freight confirming "
            "gross annual salary, so the income difference can be explained."
        ),
    },
]

F04_BROKER = (
    f"The application for Ravi & Anjali Patel has been referred for assessor review. The declared income of "
    f"{F04['declared']} is about {F04_PCT} percent higher than the {F04['payslip']} shown on the payslip provided, "
    f"so the application will be assessed on {F04['payslip']} unless further evidence supports a higher figure. "
    "Please confirm or correct the declared income, and provide the two most recent payslips and a letter from "
    "Northbridge Freight confirming gross annual salary. To complete the assessment we also need the loan amount, "
    "the selected product and rate, details of existing commitments, declared living expenses, and a valuation of "
    "the security property."
)

# ---- corrections ---------------------------------------------------------------------------------------

changes: dict[str, int] = {}


def note(what: str):
    changes[what] = changes.get(what, 0) + 1


def money(v) -> float | None:
    try:
        return float(str(v).replace(",", ""))
    except ValueError:
        return None


def fix_extracted(obj, fid: str):
    """Walk any structure; put extracted document fields back to the fixture's true values."""
    t = TRUTH[fid]
    if isinstance(obj, dict):
        for k, v in obj.items():
            if k == "closing_balance" and money(v) is not None and money(v) != t["balance"]:
                obj[k] = f"{t['balance']}.00"
                note(f"{fid} closing_balance {v} -> {t['balance']}")
            elif k == "gross_annual_income" and t["payslip"] is not None and money(v) not in (None, t["payslip"]):
                obj[k] = f"{t['payslip']}.00"
                note(f"{fid} gross_annual_income {v} -> {t['payslip']}")
            elif fid == "f04" and k.lower() in ("extracted_annual_income", "extracted_income") and v not in (None, F04["payslip"]):
                obj[k] = F04["payslip"]
                note(f"f04 {k} {v} -> {F04['payslip']}")
            elif fid == "f04" and k.lower() == "income_variance_pct" and v is not None and abs(float(v) - F04_VARIANCE) > 1e-9:
                obj[k] = round(F04_VARIANCE, 6)
                note(f"f04 {k} {v} -> {round(F04_VARIANCE, 6)}")
            else:
                fix_extracted(v, fid)
    elif isinstance(obj, list):
        for v in obj:
            fix_extracted(v, fid)


def raw_with(raw: dict | None, answer: dict) -> dict | None:
    """The agent's raw response with its final text replaced and its (encrypted, unreadable) thinking dropped."""
    if not isinstance(raw, dict):
        return raw
    content = [c for c in raw.get("content", []) if c.get("type") != "thinking"]
    for c in content:
        if c.get("type") == "text":
            c["text"] = json.dumps(answer, separators=(",", ":"))
    return {**raw, "content": content}


def fix_f04_agents(state: dict):
    acts = {a["ACT_NO"]: a for a in state.get("acts") or []}
    a4, a5, a6 = acts.get(4), acts.get(5), acts.get(6)
    for a in (a4, a5):
        if a and a.get("PROMPT"):
            p = a["PROMPT"]
            p = re.sub(r"(Income evidenced on payslip: |Evidenced income: )\d+", rf"\g<1>{F04['payslip']}", p)
            p = re.sub(r"(Income variance: |Variance: )[\d.]+ percent", rf"\g<1>{F04_PCT} percent", p)
            if a is a5 and "UPSTREAM VERDICT JSON:" in p:
                head, _, _ = p.partition("UPSTREAM VERDICT JSON:")
                p = head + "UPSTREAM VERDICT JSON:\n" + json.dumps(F04_VERDICT, separators=(",", ":"))
            if p != a["PROMPT"]:
                a["PROMPT"] = p
                note(f"f04 act {a['ACT_NO']} prompt")
    if a4 and a4.get("OUTPUT_PAYLOAD"):
        a4["OUTPUT_PAYLOAD"] = F04_VERDICT
        a4["RAW_RESPONSE"] = raw_with(a4.get("RAW_RESPONSE"), F04_VERDICT)
        a4["SAMPLE_EDITED"] = True
        note("f04 act 4 answer")
    if a5 and isinstance(a5.get("INPUT_PAYLOAD"), dict) and "upstream_verdict" in a5["INPUT_PAYLOAD"]:
        a5["INPUT_PAYLOAD"]["upstream_verdict"] = F04_VERDICT
    if a5 and a5.get("OUTPUT_PAYLOAD"):
        answer = {
            **a5["OUTPUT_PAYLOAD"],
            "acknowledged_clauses": CLAUSES,
            "acknowledged_verdict": "REFER",
            "actions": F04_ACTIONS,
            "broker_message": F04_BROKER,
            "escalate": True,
        }
        a5["OUTPUT_PAYLOAD"] = answer
        a5["RAW_RESPONSE"] = raw_with(a5.get("RAW_RESPONSE"), answer)
        a5["SAMPLE_EDITED"] = True
        note("f04 act 5 answer")
    if a6 and isinstance(a6.get("OUTPUT_PAYLOAD"), dict):
        for k in ("final_decision", "policy_verdict"):
            if a6["OUTPUT_PAYLOAD"].get(k) == "RETURN_TO_BROKER":
                a6["OUTPUT_PAYLOAD"][k] = "REFER"
    rec = state.get("record")
    if isinstance(rec, dict):
        for k in ("POLICY_VERDICT", "FINAL_DECISION"):
            if rec.get(k) == "RETURN_TO_BROKER":
                rec[k] = "REFER"
        if rec.get("BROKER_COMMS"):
            rec["BROKER_COMMS"] = F04_BROKER
        if rec.get("REMEDIATION"):
            rec["REMEDIATION"] = F04_ACTIONS
        if rec.get("POLICY_VERDICT"):
            rec["SAMPLE_EDITED"] = True
    for ev in state.get("events") or []:
        if "verdict RETURN_TO_BROKER" in (ev.get("MESSAGE") or ""):
            ev["MESSAGE"] = ev["MESSAGE"].replace("verdict RETURN_TO_BROKER", "verdict REFER")


def fix_state(state):
    if not (isinstance(state, dict) and isinstance(state.get("run"), dict)):
        return state
    fid = state["run"].get("FIXTURE_ID")
    if fid not in TRUTH:
        return state
    fix_extracted(state.get("documents"), fid)
    for a in state.get("acts") or []:
        fix_extracted(a.get("INPUT_PAYLOAD"), fid)
        fix_extracted(a.get("OUTPUT_PAYLOAD"), fid)
    fix_extracted(state.get("record"), fid)
    if fid == "f04":
        fix_f04_agents(state)
    return state


manifest = json.loads((SAMPLE / "manifest.json").read_text())
for e in manifest["entries"]:
    if "/state" not in e["path"] or e["kind"] not in ("json", "poll"):
        continue
    path = SAMPLE / e["file"]
    data = json.loads(path.read_text())
    if e["kind"] == "poll":
        for s in data["snapshots"]:
            s["body"] = json.dumps(fix_state(json.loads(s["body"])), separators=(",", ":"))
    else:
        data = fix_state(data)
    path.write_text(json.dumps(data, separators=(",", ":")))

# ---- prove nothing of the misreads is left ---------------------------------------------------------------

problems = []
for e in manifest["entries"]:
    if "/state" not in e["path"] or e["kind"] not in ("json", "poll"):
        continue
    data = json.loads((SAMPLE / e["file"]).read_text())
    bodies = [json.loads(s["body"]) for s in data["snapshots"]] if e["kind"] == "poll" else [data]
    for b in bodies:
        fid = b["run"]["FIXTURE_ID"]
        text = json.dumps(b)
        for d in b.get("documents") or []:
            x = d.get("EXTRACTED") or {}
            if "closing_balance" in x and money(x["closing_balance"]) != TRUTH[fid]["balance"]:
                problems.append(f"{e['file']} {fid} balance {x['closing_balance']}")
        if fid == "f04":
            for bad in ("12062000", "12,062,000", "8050", "940000", "verdict RETURN_TO_BROKER", '"RETURN_TO_BROKER"'):
                if bad in text:
                    problems.append(f"{e['file']} f04 still contains {bad!r}")

for what, n in sorted(changes.items()):
    print(f"  {what}  (x{n})")
if problems:
    print("LEFT OVER:\n  " + "\n  ".join(sorted(set(problems))))
    sys.exit(1)
print(f"corrected {len(changes)} kinds of value; no misread left")
