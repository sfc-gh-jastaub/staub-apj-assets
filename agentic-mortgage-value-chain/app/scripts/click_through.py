"""Click through the static sample like a visitor, at the URL paths GitHub Pages will use.
Copied from the staub-asset-hub-add-new-project skill; fill in `steps()` for this app.

    uv run --with playwright python scripts/click_through.py --site-root docs --repo my-repo [--images docs/images] [--dark]
    uv run --with playwright python scripts/click_through.py --site-root . --repo staub-apj-assets --path my-demo/try

--site-root  the folder GitHub Pages publishes (docs/ for an own repo; the repo root for the hub)
--repo       the repository name, i.e. the first path segment on github.io
--path       the sample under the site root (default: try)
--password   the sample password, if it was built with SAMPLE_PASSWORD
--images     also save the guide's screenshots (JPEG, 1440x900 at 1.5x) to this folder

Fails on any page error, console error, 4xx/5xx response or "[sample] not recorded" warning: each one is
something a visitor would hit. Desktop only (1440x900, or 1280x900 with --narrow), light or --dark.
"""

import argparse
import functools
import http.server
import shutil
import sys
import tempfile
import threading
import time
from pathlib import Path

from playwright.sync_api import Page, sync_playwright

ap = argparse.ArgumentParser()
ap.add_argument("--site-root", required=True)
ap.add_argument("--repo", required=True)
ap.add_argument("--path", default="try")
ap.add_argument("--password")
ap.add_argument("--images")
ap.add_argument("--dark", action="store_true")
ap.add_argument("--narrow", action="store_true")
ap.add_argument("--port", type=int, default=8765)
args = ap.parse_args()

THEME = "dark" if args.dark else "light"
SHOTS = Path(tempfile.gettempdir()) / f"{args.repo}-shots-{THEME}"
SHOTS.mkdir(parents=True, exist_ok=True)
t0 = time.time()


def shot(page: Page, name: str, guide: str | None = None):
    """Save a review shot; with --images also the guide image `guide`.jpg."""
    page.wait_for_timeout(800)
    page.screenshot(path=str(SHOTS / f"{name}.png"))
    note = ""
    if args.images and guide:
        out = Path(args.images)
        out.mkdir(parents=True, exist_ok=True)
        page.screenshot(path=str(out / f"{guide}{'-dark' if args.dark else ''}.jpg"), type="jpeg", quality=80)
        note = f"  -> {out}/{guide}.jpg"
    print(f"{name:<24} +{time.time() - t0:5.1f}s{note}")


def acts_done(page: Page, n: int, timeout: int = 60000):
    """Wait until n acts on the rail read DONE (the replayed poll has reached them)."""
    page.wait_for_function(f"document.querySelectorAll('.rail .act[data-status=\"DONE\"]').length >= {n}", timeout=timeout)


def act(page: Page, n: int):
    page.locator(".rail .act").nth(n - 1).click()


def scroll_to(page: Page, text: str):
    """Bring a panel heading to the top of the viewport (below the sticky nothing: this app has no sticky bar)."""
    page.get_by_text(text, exact=True).first.evaluate("el => { el.scrollIntoView({ block: 'start' }); window.scrollBy(0, -16); }")


def steps(page: Page, base: str):
    """The recorded story (capture.config.mjs): seeded portfolio, one autonomous run, one gated run."""
    page.goto(base + "/")
    page.get_by_text("Static sample").first.wait_for(timeout=20000)
    page.get_by_text("Runs by router outcome").wait_for(timeout=20000)
    page.get_by_text("EXTRACTION FAILED · 1").wait_for(timeout=20000)
    shot(page, "01-opening", "01-console")

    # Setup tab: the submission about to go in, with its documents read from the stage.
    page.get_by_role("tab", name="Setup & context").click()
    page.get_by_text("Incoming submission").wait_for(timeout=10000)
    page.get_by_role("button", name="open PDF").first.click()
    page.wait_for_timeout(1500)
    shot(page, "02-submission", "02-submission")
    page.locator(".flow").scroll_into_view_if_needed()
    shot(page, "03-architecture", "03-architecture")
    page.get_by_role("tab", name="Run").click()

    # Scene 1: autonomous, single.
    page.get_by_role("button", name="Replay the recorded run").click()
    page.wait_for_function("document.querySelectorAll('.rail .act[data-status=\"RUNNING\"]').length >= 1", timeout=20000)
    shot(page, "04-running")
    acts_done(page, 6)
    act(page, 4)
    page.get_by_text("AGENT INTERNALS").first.wait_for(timeout=10000)
    shot(page, "05-autonomous-done")
    scroll_to(page, "Act 4 detail")
    shot(page, "05b-agent-internals", "04-agent-internals")
    page.evaluate("window.scrollTo(0, 0)")
    page.get_by_text("Sample AI response · Policy & Serviceability agent").first.wait_for(timeout=5000)

    # Scene 2: gated, single. Parks at the act 4 gate before the agent runs.
    page.get_by_role("button", name="Gated", exact=True).click()
    page.get_by_role("button", name="Replay the recorded run").click()
    page.get_by_text("Gate — act 4").first.wait_for(timeout=60000)
    shot(page, "06-gate-act4", "05-gate-act4")

    # Scene 3: authorise; the agent runs and parks at the act 5 gate with its verdict.
    page.get_by_role("button", name="Authorise assessment").click()
    page.get_by_text("Gate — act 5").first.wait_for(timeout=90000)
    page.get_by_text("CLAUSES CITED — retrieved by the agent").wait_for(timeout=5000)
    shot(page, "07-gate-act5", "06-gate-act5")

    # Scene 4: approve the verdict; the run completes.
    page.get_by_role("button", name="Approve verdict").click()
    acts_done(page, 6, timeout=90000)
    page.get_by_text("That is the end of the recording").wait_for(timeout=20000)
    act(page, 5)
    page.get_by_text("AGENT INTERNALS").first.wait_for(timeout=10000)
    shot(page, "08-gated-done")
    scroll_to(page, "Runs by router outcome")
    shot(page, "08b-portfolio", "07-portfolio")
    page.evaluate("window.scrollTo(0, 0)")

    # A seeded run that never reached an agent: the router refused an unusable file, acts 4 and 5 never ran.
    page.get_by_role("button", name="Grace Adeyemi").click()
    page.wait_for_function("document.querySelectorAll('.rail .act[data-status=\"PENDING\"]').length === 2", timeout=20000)
    acts_done(page, 4, timeout=20000)
    page.evaluate("window.scrollTo(0, 0)")
    shot(page, "09-incomplete", "08-incomplete")

    # The sample's Start over returns to the opening scene.
    page.get_by_role("button", name="Start over").click()
    page.get_by_text("demo ready").wait_for(timeout=20000)
    page.get_by_role("button", name="Replay the recorded run").wait_for(timeout=20000)
    shot(page, "10-start-over")


# Serve <tmp>/<repo>/ -> site root, so every URL matches github.io/<repo>/...
serve_root = Path(tempfile.mkdtemp())
(serve_root / args.repo).symlink_to(Path(args.site_root).resolve(), target_is_directory=True)
class QuietHandler(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *a):  # keep the output to the flow and its problems
        pass


handler = functools.partial(QuietHandler, directory=str(serve_root))
server = http.server.ThreadingHTTPServer(("127.0.0.1", args.port), handler)
threading.Thread(target=server.serve_forever, daemon=True).start()
base = f"http://127.0.0.1:{args.port}/{args.repo}/{args.path.strip('/')}"

problems = []
try:
    with sync_playwright() as p:
        browser = p.chromium.launch()
        width = 1280 if args.narrow else 1440
        ctx = browser.new_context(viewport={"width": width, "height": 900}, color_scheme=THEME, device_scale_factor=1.5 if args.images else 1)
        ctx.add_init_script(f"try {{ localStorage.setItem('theme', '{THEME}') }} catch (e) {{}}")
        page = ctx.new_page()
        page.on("pageerror", lambda e: problems.append(f"pageerror: {e}"))
        page.on("console", lambda m: problems.append(f"console {m.type}: {m.text}") if m.type == "error" or "[sample] not recorded" in m.text else None)
        page.on("response", lambda r: problems.append(f"{r.status} {r.url}") if r.status >= 400 else None)

        page.goto(base + "/")
        page.evaluate("Object.keys(localStorage).filter(k => k.startsWith('sample:')).forEach(k => localStorage.removeItem(k))")
        if args.password:
            page.reload()
            page.get_by_label("Password").fill(args.password)
            page.get_by_role("button", name="Open the demo").click()
        steps(page, base)

        # A deep link loads on its own (GitHub Pages serves each route's index.html; trailingSlash: true).
        page.goto(base + "/")
        browser.close()
finally:
    server.shutdown()
    shutil.rmtree(serve_root, ignore_errors=True)

print(f"flow took {time.time() - t0:.1f}s; review shots in {SHOTS}")
if problems:
    print("PROBLEMS:\n  " + "\n  ".join(sorted(set(problems))))
    sys.exit(1)
print("no page errors, console errors, failed requests or unrecorded calls")
