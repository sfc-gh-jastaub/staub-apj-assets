#!/usr/bin/env python3
"""Leak scan before publishing a static sample to a public GitHub Pages repo.

Copied from the staub-asset-hub-add-new-project skill. Exits 1 on any finding, so it can gate a push.

    python3 scripts/scrub_check.py docs/ sample-data/ [--term <account locator> --term "<customer name>" ...] [--allow-email <address>]

Scans every file (text and binary, including JS bundles, source maps and PDFs) for:
  - Snowflake account hosts and app endpoints, private links and stage buckets
  - presigned/signed URL parameters (S3, Azure SAS, GCS), which also expose the account's stage
  - tokens and keys: Snowflake session/PAT tokens, JWTs, private keys, GitHub and AWS keys
  - local file paths (/Users/...) and e-mail addresses (warning list you can allow)
  - every --term you pass: account locator, user names, connection names, real customer names
"""

import argparse
import re
import sys
from pathlib import Path

PATTERNS = {
    "Snowflake account host": r"[a-z0-9][a-z0-9_.-]*\.(?:snowflakecomputing\.(?:com|app|cn)|privatelink\.snowflakecomputing\.com)",
    "Snowflake app endpoint": r"[a-z0-9-]+\.snowflakecomputing\.app",
    "Stage bucket": r"sfc-[a-z0-9-]*-(?:customer|ds\d+)-stage|[a-z0-9-]+\.s3[.-][a-z0-9-]*\.?amazonaws\.com/[a-z0-9]{4,}stage",
    "Presigned URL signature": r"X-Amz-(?:Signature|Credential|Security-Token)=|[?&]sig=[A-Za-z0-9%]{20,}|X-Goog-Signature=",
    "Snowflake token": r"ver:\d+-hint:\d+-[A-Za-z0-9+/=]{20,}|Snowflake Token=\"[^\"]+\"",
    "JWT": r"eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}",
    "Private key": r"-----BEGIN (?:RSA |EC |ENCRYPTED |OPENSSH )?PRIVATE KEY-----",
    "GitHub token": r"\bgh[pousr]_[A-Za-z0-9]{30,}\b|\bgithub_pat_[A-Za-z0-9_]{40,}\b",
    "AWS access key": r"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b",
    "Local path": r"/Users/[A-Za-z0-9._-]+/|C:\\\\Users\\\\[A-Za-z0-9._-]+",
}
EMAIL = r"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"
# Addresses that appear in framework bundles or are clearly placeholders.
EMAIL_OK = re.compile(r"@(?:example\.(?:com|org)|test\.com|localhost|users\.noreply\.github\.com|sentry\.io)$|^noreply@", re.I)
SKIP_DIRS = {".git", "node_modules", ".next", ".next-try", "__pycache__", ".venv"}


def files(roots):
    for root in roots:
        p = Path(root)
        if p.is_file():
            yield p
        elif p.is_dir():
            for f in p.rglob("*"):
                if f.is_file() and not SKIP_DIRS.intersection(f.parts):
                    yield f
        else:
            print(f"warning: {root} does not exist", file=sys.stderr)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("paths", nargs="+", help="folders or files that will be published")
    ap.add_argument("--term", action="append", default=[], help="text that must not appear (case-insensitive); repeat")
    ap.add_argument("--allow-email", action="append", default=[], help="an address that may appear; repeat")
    args = ap.parse_args()

    checks = [(name, re.compile(rx.encode(), re.I)) for name, rx in PATTERNS.items()]
    checks += [(f"term '{t}'", re.compile(re.escape(t).encode(), re.I)) for t in args.term if t.strip()]
    email_rx = re.compile(EMAIL.encode())
    allowed = {e.lower() for e in args.allow_email}

    findings, emails, scanned = [], {}, 0
    for f in files(args.paths):
        scanned += 1
        data = f.read_bytes()
        for name, rx in checks:
            for m in rx.finditer(data):
                start = max(0, m.start() - 40)
                context = data[start : m.end() + 40].decode("latin-1").replace("\n", " ")
                findings.append(f"{name}: {f} …{context}…")
                break  # one per pattern per file keeps the report readable
        for m in email_rx.finditer(data):
            addr = m.group().decode("latin-1")
            if not EMAIL_OK.search(addr) and addr.lower() not in allowed:
                emails.setdefault(addr, f)

    print(f"scanned {scanned} files")
    for line in findings:
        print("  ✗ " + line)
    for addr, f in sorted(emails.items()):
        print(f"  ✗ e-mail {addr} in {f} (allow it with --allow-email if it is meant to be public)")
    if findings or emails:
        print(f"{len(findings) + len(emails)} finding(s): fix the capture (or the app's responses) and rebuild before publishing")
        sys.exit(1)
    print("no findings")


if __name__ == "__main__":
    main()
