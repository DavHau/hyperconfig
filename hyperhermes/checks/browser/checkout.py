"""The whole card purchase on a hosted checkout, for the browser check (default.nix): run as alice
with hermes' own interpreter, through hermes' tool registry like the agent loop, against her real
camofox-browser (as every agent's browser module builds it) and site.py's /checkout-hosted.

  checkout <shop> <processor>
      The shop page embeds the processor's card frame (cross-origin); the card frame embeds two
      more cross-origin frames: /agree (a ref button and an unlabelled Confirm button) and the
      captcha (captcha-site.py). In order:
        - browser_vault fill writes the TEST card into the processor frame (consent stubbed: no
          prompt headless) and its result carries no card value;
        - browser_snapshot (whole, scope=, diff=) shows the filled fields as the mask, never a card
          value, in any form (digits grouped or not, expiry, CVC);
        - browser_vision's screenshot (the image the model would get) has no card value: OCR finds
          none, while the control, the same page with the same TEST card typed by the page into an
          unfilled field, OCR does read; the pixels of the filled fields' boxes are the mask's;
        - the page re-creates a filled field with the value regrouped: still masked;
        - browser_click with a ref clicks "I agree" inside the frame nested in the card frame;
        - browser_click with x, y (from the screenshot's viewport) clicks the unlabelled Confirm button
          there;
        - browser_solve_captcha solves the captcha two frames down;
        - browser_click on Pay submits the form: the processor receives the real card values;
        - after the submit (the filled fields gone), browser_vision works and shows no mask.
      Fail closed: when masking a filled field fails, browser_vision is refused (capture_refused) and
      sends nothing.

Exits 1 on the first failed check; every check prints a PASS/FAIL line.
"""
import base64
import io
import json
import re
import os
import subprocess
import sys
import time

home = os.environ["HERMES_HOME"]
os.makedirs(home, exist_ok=True)
with open(os.path.join(home, "config.yaml"), "w") as f:
    f.write("browser:\n  cloud_provider: camofox\n  command_timeout: 65\n  allow_private_urls: true\n"
            "plugins:\n  enabled: [camofox]\n"
            "agent:\n  disabled_toolsets: [browser-use, browser-cdp]\n")
os.makedirs(os.path.join(home, "plugins"), exist_ok=True)
if not os.path.lexists(os.path.join(home, "plugins", "camofox")):
    os.symlink(os.environ["CAMOFOX_PLUGIN"], os.path.join(home, "plugins", "camofox"))
    with open(os.environ["CAMOFOX_PLUGIN_RECORD"]) as src, \
            open(os.path.join(home, "plugins", ".install-metadata.json"), "w") as dst:
        dst.write('{"camofox": ' + src.read() + '}')
os.makedirs(os.environ["TERMINAL_CWD"], exist_ok=True)

import importlib  # noqa: E402
from unittest.mock import patch  # noqa: E402

import requests  # noqa: E402
from PIL import Image  # noqa: E402

import model_tools  # noqa: E402,F401  (discovers the plugins)

bc = importlib.import_module("hermes_plugins.camofox.camofox_client")
tools = importlib.import_module("hermes_plugins.camofox.camofox_tools")
from agent.browser_page_registry import backend_for_task  # noqa: E402
from agent.vault_store import get_vault_store  # noqa: E402
from tools import browser_vault_tool as vault_tool  # noqa: E402
from tools.registry import registry  # noqa: E402

TESSERACT = os.environ["TESSERACT"]
# A test card number (Stripe's), never a real one.
CARD = {"card_number": "4242424242424242", "cardholder_name": "Test User", "exp_month": "12", "exp_year": "2034",
        "cvc": "987", "billing_postal_code": "10115"}
SECRETS = ["4242424242424242", "4242 4242 4242 4242", "4242-4242-4242-4242", "12/34", "987"]
T = "checkout-a"


def check(cond, what):
    print(("PASS " if cond else "FAIL ") + what, flush=True)
    if not cond:
        sys.exit(1)


def clean(text):
    # Ids the server makes (tab, download, frame UUIDs) are random hex: one holding "987" (the CVC) is no leak.
    text = re.sub(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", "<id>", str(text))
    return not any(s in text for s in SECRETS)


def call(name, **args):
    out = registry.dispatch(name, args, task_id=T)
    shown = out if isinstance(out, str) else json.dumps({k: v for k, v in out.items() if k != "content"})
    print(f"--- {name}({json.dumps(args)}) -> {shown[:600]}", flush=True)
    return out


def call_json(name, **args):
    out = call(name, **args)
    check(clean(out), f"{name} carries no card value")
    return json.loads(out)


def events(origin):
    return requests.get(origin + "/events", timeout=10).json()


def ocr(images) -> str:
    """The text tesseract reads in each of ``images`` (raw image bytes), joined."""
    out = []
    for raw in images:
        buf = io.BytesIO()
        Image.open(io.BytesIO(raw)).convert("RGB").save(buf, "PNG")
        out.append(subprocess.run([TESSERACT, "stdin", "stdout", "--psm", "11"], input=buf.getvalue(),
                                  capture_output=True, check=True).stdout.decode(errors="replace"))
    return "\n".join(out)


def digits(text: str) -> str:
    return "".join(ch for ch in text if ch.isdigit())


def vision_image():
    """browser_vision's screenshot, the result, and the image as the model receives it (the native
    attachment, a resized JPEG). OCR runs on both: the full-size PNG reads best, the attachment is
    what leaves the host."""
    with patch("tools.vision_tools._should_use_native_vision_fast_path", return_value=True):
        out = call("browser_vision", question="What does the checkout show?")
    if isinstance(out, str):
        return None, json.loads(out)
    url = next(p["image_url"]["url"] for p in out["content"] if p.get("type") == "image_url")
    head, _, data = url.partition(",")
    check(head.startswith("data:image/"), "the attachment is an image")
    with open(out["meta"]["screenshot_path"], "rb") as f:
        return [f.read(), base64.b64decode(data)], out


def processor_frame(page, processor):
    deadline = time.monotonic() + 20
    while time.monotonic() < deadline:
        frames = [f for f in page.child_frames(T) if f["url"].startswith(processor + "/hosted-card")]
        if frames:
            return frames[0]["frame_id"]
        time.sleep(0.5)
    return None


def server_routes_masked(page, fid):
    """camofox-browser 1.19's server routes no hermes tool calls yet, straight with alice's key: the card
    frame echoes the filled number into a button's name (page text), and neither a snapshot's
    annotateScreenshot boxes nor a click refused as semantic_target_mismatch (its snapshot, cached as
    the tab's lastSnapshot, and the ref's actual name), nor the raw AX route's page title, hand it out
    unmasked (capture-guard.patch)."""
    check(page.evaluate_in_frame(T, fid, "(() => { const b = document.createElement('button'); b.id = 'echo'; "
                                         "b.type = 'button'; b.textContent = 'Echo'; b.setAttribute('aria-label', "
                                         "'Echo ' + document.getElementById('number').value.replace(/(\\d{4})(?=\\d)/g, '$1 ')); "
                                         "document.body.appendChild(b); return 1; })()", secret=False) == 1,
          "the card frame echoes the number into a button's accessible name")
    base, s = bc.get_camofox_url(), bc.get_session(T)
    q = {"userId": s["user_id"]}

    def get(path, **params):
        r = requests.get(f"{base}/tabs/{s['tab_id']}/{path}", params={**q, **params}, headers=bc._auth_headers(), timeout=60)
        print(f"--- GET {path} {params} -> {r.status_code} {r.text[:400]}", flush=True)
        check(clean(r.text), f"GET {path} {params} carries no card value")
        return r.json()

    snap = get("snapshot", annotateScreenshot="true")
    echo = [a for a in snap.get("screenshotAnnotations") or [] if "Echo" in str(a.get("name"))]
    check(len(echo) == 1 and "••••" in echo[0]["name"], "the echo button's screenshot annotation shows the mask")
    ref = echo[0]["refId"]
    r = requests.post(f"{base}/tabs/{s['tab_id']}/click", headers=bc._auth_headers(), timeout=60,
                      json={**q, "ref": ref, "expected_accessible_name": "Something else"})
    print(f"--- POST click {ref} (mismatch) -> {r.status_code} {r.text[:400]}", flush=True)
    check(clean(r.text), "a click refused as semantic_target_mismatch carries no card value")
    out = r.json()
    check(out.get("code") == "semantic_target_mismatch" and "••••" in out.get("snapshot", "")
          and "••••" in (out.get("actual") or {}).get("accessibleName", ""),
          "and its snapshot and the ref's actual name show the mask")
    # the refused click cached its snapshot: a later chunk read serves that copy
    cached = get("snapshot", offset="1").get("snapshot", "")
    check("Echo" in cached and "••••" in cached, "the cached copy of the refused click's snapshot shows the mask")
    check(page.evaluate_in_frame(T, fid, "(() => { document.getElementById('echo').remove(); return 1; })()",
                                 secret=False) == 1, "the echo button is gone again")
    # The raw AX route's title: the shop page copies a filled value into document.title (as a page could).
    page.evaluate(T, "(() => { document.title = 'Order 4242 4242 4242 4242'; return 1; })()", secret=False)
    ax = get("ax")
    check("••••" in ax.get("title", ""), "GET ax masks a card number in the page title")
    page_text_routes_masked(page, base, s, q)
    page.evaluate(T, "(() => { document.title = 'hosted checkout'; return 1; })()", secret=False)


def page_text_routes_masked(page, base, s, q):
    """Every other route that hands out page text (the table in capture-guard.patch's header): the shop
    page (it cannot read the card frame; the test writes the TEST card number it knows) mirrors the
    filled number into its title, url fragment, element text, a link, an image's alt, a download's
    name and an evaluate result, and opens a second tab on a url holding it. Each answer must show
    the mask or no number at all. Every path is checked (and printed) before the first failure
    stops the run, so a run against an unguarded server lists all of them."""
    failed = []

    def soft(cond, what):
        print(("PASS " if cond else "FAIL ") + what, flush=True)
        if not cond:
            failed.append(what)

    h = bc._auth_headers()
    tab = s["tab_id"]

    def req(method, path, what, **kw):
        r = requests.request(method, f"{base}{path}", headers=h, timeout=60, **kw)
        print(f"--- {method} {path} -> {r.status_code} {r.text[:400]}", flush=True)
        # (a url carries the number with %20 or + between groups: compared without separators)
        flat = r.text.replace("%20", "").replace("+", "").replace(" ", "").replace("-", "")
        soft(clean(r.text) and CARD["card_number"] not in flat, f"{what} carries no card value")
        try:
            return r, r.json()
        except ValueError:
            return r, {}

    url0 = page.evaluate(T, "location.href", secret=False)
    num = CARD["card_number"]
    grouped = " ".join(num[i:i + 4] for i in range(0, 16, 4))
    page.evaluate(T, "(() => { document.title = 'Order " + grouped + "'; history.replaceState(null, '', '#card-" + num + "');"
                     " for (const t of ['Pick " + grouped + "', 'Pick " + grouped + " again']) { const d = document.createElement('div');"
                     " d.className = 'dup'; d.textContent = t; document.body.appendChild(d); }"
                     " const a = document.createElement('a'); a.className = 'dup'; a.href = 'http://127.0.0.1:8765/#" + num + "';"
                     " a.textContent = 'Receipt " + grouped + "'; document.body.appendChild(a);"
                     " const i = document.createElement('img'); i.className = 'dup'; i.alt = 'Card " + grouped + "'; i.src = '/x-" + num + ".png';"
                     " document.body.appendChild(i); return 1; })()", secret=False)

    # agent-actions.patch: click by text with two matches lists them (their text) in a 422.
    r, out = req("POST", f"/tabs/{tab}/click", "a click by ambiguous text (422 listing the matches)", json={**q, "text": "Pick"})
    soft(r.status_code == 422 and out.get("code") == "text_not_matched" and "••••" in out.get("error", ""),
         "the ambiguous-click 422 lists the matches with the number masked")
    # GET /tabs: title and url (the fragment the page set).
    r, out = req("GET", "/tabs", "GET /tabs", params=q)
    mine = [t for t in out.get("tabs") or [] if t.get("tabId") == tab]
    soft(len(mine) == 1 and "••••" in mine[0].get("title", "") and "••••" in mine[0].get("url", ""),
         "GET /tabs masks the number in the tab's title and url")
    # The url in a tab route's answer (stats, snapshot), link texts and hrefs, image alts and srcs.
    r, out = req("GET", f"/tabs/{tab}/stats", "GET stats", params=q)
    soft("••••" in out.get("url", ""), "GET stats masks the number in the url")
    r, out = req("GET", f"/tabs/{tab}/links", "GET links", params={**q, "limit": "200"})
    soft(any("••••" in ln.get("text", "") for ln in out.get("links") or []), "GET links masks the number in a link's text")
    r, out = req("GET", f"/tabs/{tab}/images", "GET images", params=q)
    soft(any("••••" in im.get("alt", "") for im in out.get("images") or []), "GET images masks the number in an image's alt")
    # evaluate (browser_console's route): a script reading the title back.
    r, out = req("POST", f"/tabs/{tab}/evaluate", "POST evaluate reading the title", json={**q, "expression": "document.title"})
    soft("••••" in str(out.get("result", "")), "POST evaluate masks the number in its result")
    # ... also under a key the server uses for its own ids, and split into small numbers (masked
    # digits are no JSON number: the answer is refused, 409 capture_refused; either way no number)
    r, out = req("POST", f"/tabs/{tab}/evaluate", "POST evaluate returning {id, code, groups}",
                 json={**q, "expression": "({id: " + num + ", code: document.title, groups: [" + grouped.replace(" ", ",") + "]})"})
    res = out.get("result") or {}
    soft((r.status_code == 409 and out.get("code") == "capture_refused")
         or (isinstance(res, dict) and "••••" in str(res.get("code", "")) and num not in json.dumps(res)),
         "POST evaluate masks or refuses the number under server-like keys and as small numbers")
    # A download the page names after the number: the listing and the content route's header.
    page.evaluate(T, "(() => { const a = document.createElement('a'); a.href = URL.createObjectURL(new Blob(['receipt']));"
                     " a.download = 'receipt-" + num + ".txt'; document.body.appendChild(a); a.click(); a.remove(); return 1; })()",
                  secret=False)
    dl, lst = [], None
    deadline = time.monotonic() + 15
    while lst is None or (time.monotonic() < deadline and not dl):
        lst = requests.get(f"{base}/tabs/{tab}/downloads", params=q, headers=h, timeout=60)
        dl = [d for d in (lst.json().get("downloads") or []) if "receipt" in str(d.get("filename"))]
        if not dl:
            time.sleep(0.5)
    print(f"--- GET downloads -> {lst.status_code} {lst.text[:400]}", flush=True)
    soft(len(dl) == 1 and clean(lst.text) and "••••" in dl[0].get("filename", ""),
         "GET downloads masks the number in a page-named download's filename")
    if dl:
        c = requests.get(f"{base}/tabs/{tab}/downloads/{dl[0]['id']}/content", params=q, headers=h, timeout=60)
        cd = c.headers.get("Content-Disposition", "")
        print(f"--- GET downloads/content -> {c.status_code} Content-Disposition: {cd}", flush=True)
        soft(c.status_code == 200 and num not in cd and "4242" not in cd.replace("%E2%80%A2", ""),
             "the download's Content-Disposition carries no card value")
    # POST /tabs/open and a navigate of that second tab: their urls (and title) hold the number.
    r, out = req("POST", "/tabs/open", "POST /tabs/open", json={**q, "url": f"http://127.0.0.1:8765/actions#card-{num}"})
    second = out.get("tabId")
    soft(r.status_code == 200 and "••••" in out.get("url", ""), "POST /tabs/open masks the number in the new tab's url")
    if second:
        r, out = req("POST", f"/tabs/{second}/navigate", "POST navigate", json={**q, "url": f"http://127.0.0.1:8765/actions-done#to-{grouped}"})
        soft(r.status_code == 200 and "••••" in out.get("url", ""), "POST navigate masks the number in the url it answers")
        req("DELETE", f"/tabs/{second}", "DELETE the second tab", params=q)

    page.evaluate(T, "(() => { document.querySelectorAll('.dup').forEach((e) => e.remove());"
                     " history.replaceState(null, '', " + json.dumps(url0) + "); return 1; })()", secret=False)
    check(not failed, f"every route with page text masks the number ({len(failed)} did not: {failed})")


def checkout(shop, processor):
    # /state reads and clears: drop a solve an earlier subtest (captcha.py) left there.
    requests.get("http://127.0.0.1:8766/state", timeout=10)
    meta = get_vault_store().add_item("payment", "test card", CARD, origin=shop)
    asked = []

    def consent(*args, **kwargs):
        asked.append(args[0])
        return "accept"

    events(processor), events(shop)
    check(call_json("browser_navigate", url=shop + "/checkout-hosted").get("success") is True, "the hosted checkout loads")
    page = backend_for_task(T)
    fid = processor_frame(page, processor)
    check(fid is not None, "its card frame from the processor origin is there")

    # Control first: OCR reads a card number the PAGE wrote (not the vault) in the shop's own field.
    page.evaluate(T, "(() => { document.getElementById('ref').value = '4242 4242 4242 4242'; return 1; })()", secret=False)
    # (the page's fonts and frames settle first: OCR of a half-drawn page reads nothing)
    for _ in range(5):
        png, _ = vision_image()
        seen = ocr(png) if png is not None else ""
        if "4242424242424242" in digits(seen):
            break
        time.sleep(1)
    print("OCR control:", " ".join(seen.split())[:200], flush=True)
    check("4242424242424242" in digits(seen), "control: OCR reads a card number on the page")
    page.evaluate(T, "(() => { document.getElementById('ref').value = ''; return 1; })()", secret=False)

    with patch.object(vault_tool, "PAYMENT_FRAME_ORIGINS", vault_tool.PAYMENT_FRAME_ORIGINS | {processor}), \
            patch("approval.prompt.request_elicitation_consent", side_effect=consent):
        out = call_json("browser_vault", action="fill", handle=meta.id)
    check(out.get("success") is True and out.get("frames") == [processor] and len(asked) == 1,
          "the vault fills the card into the processor frame after one confirmation")
    fid = processor_frame(page, processor)
    real = page.evaluate_in_frame(T, fid, "document.getElementById('number').value + '|' + document.getElementById('cvc').value",
                                  secret=False)
    check(real == CARD["card_number"] + "|" + CARD["cvc"], "the frame holds the real card")

    # Snapshots: whole, scoped and as a diff, never a value; the filled fields show as the mask.
    snap = call_json("browser_snapshot")
    check("••••" in snap["snapshot"], "the snapshot shows the filled fields as the mask")
    scoped = call_json("browser_snapshot", scope="iframe")
    check(scoped.get("scope") == "iframe" and "••••" in scoped["snapshot"] and len(scoped["snapshot"]) <= len(snap["snapshot"]),
          "a snapshot scoped to the frames is no bigger and masked")
    again = call_json("browser_snapshot", diff=True)
    check(again.get("diff") is True and again["snapshot"] == "(unchanged)", "diff=true on an unchanged page says so")
    images = call_json("browser_get_images")
    check(images.get("success") is True, "browser_get_images works on the filled page")
    server_routes_masked(page, fid)

    # The screenshot the model gets: no card value, read by OCR or present as pixels of the field.
    png, vis = vision_image()
    check(png is not None, "browser_vision returns the screenshot")
    text = ocr(png)
    print("OCR:", " ".join(text.split())[:400], flush=True)
    check("4242424242424242" not in digits(text) and "4242" not in text and "987" not in text,
          "OCR finds no card value in the screenshot (the field, nor the page's previews mirroring it, whole or in spans; the shop's root is narrower than the viewport)")
    check(page.evaluate_in_frame(T, fid, "document.getElementById('preview').textContent", secret=False)
          == "4242 4242 4242 4242", "control: the card preview mirrors the number as the page's own text")
    check(page.evaluate_in_frame(T, fid, "document.getElementById('groups').textContent.replace(/\\s/g, '')", secret=False)
          == "4242424242424242", "control: a second preview splits the number into one span per group")
    vp = vis["meta"].get("viewport") or {}
    check(vp.get("width", 0) > 0, "the screenshot names its viewport for coordinate clicks")
    # Pixels: the card number field's box (shop frame at y 60, field at the card frame's top left; CSS px
    # times the screenshot's scale) holds only the mask's two greys, no text.
    full = Image.open(io.BytesIO(png[0])).convert("RGB")
    scale = full.width / vp["width"]
    box = full.crop((int(12 * scale), int(66 * scale), int(200 * scale), int(84 * scale)))
    colours = {c for _, c in box.getcolors(1 << 20)}
    print("field pixels:", sorted(colours)[:6], flush=True)
    check(colours <= {(0x33, 0x33, 0x33), (0x77, 0x77, 0x77)}, "the card number field is painted over in the image")

    # The page swaps the filled field for a new one holding the value regrouped: still masked.
    page.evaluate_in_frame(T, fid, "(() => { const o = document.getElementById('number'); const e = o.cloneNode(); "
                                   "e.value = o.value.replace(/(\\d{4})(?=\\d)/g, '$1 '); o.replaceWith(e); return 1; })()",
                           secret=False)
    page.evaluate_in_frame(T, fid, "(() => { const o = document.getElementById('cvc'); const e = o.cloneNode(); "
                                   "e.value = o.value; o.replaceWith(e); return 1; })()", secret=False)
    snap = call_json("browser_snapshot")
    png, _ = vision_image()
    seen = ocr(png) if png is not None else ""
    check(png is not None and "4242" not in seen and "987" not in seen,
          "re-created fields holding the values (number regrouped, CVC) are masked too")

    # A ref click inside the frame nested in the card frame.
    snap = call_json("browser_snapshot")["snapshot"]
    ref = next((line.split("[", 1)[1].split("]", 1)[0] for line in snap.split("\n")
                if 'button "I agree"' in line and "[" in line), None)
    check(ref is not None, "the nested frame's button has a ref")
    check(call_json("browser_click", ref="@" + ref).get("success") is True, "browser_click on that ref succeeds")
    deadline = time.monotonic() + 10
    got = []
    while time.monotonic() < deadline and not any(e["event"] == "agreed" for e in got):
        got += events(processor)
        time.sleep(0.3)
    check(any(e["event"] == "agreed" for e in got), "the click reached the button two frames down")

    # A coordinate click: the unlabelled Confirm button sits at (200, 220) of the viewport.
    check(call_json("browser_click", x=200, y=220).get("success") is True, "browser_click at x, y succeeds")
    deadline = time.monotonic() + 10
    got = []
    while time.monotonic() < deadline and not any(e["event"] == "confirmed" for e in got):
        got += events(processor)
        time.sleep(0.3)
    check(any(e["event"] == "confirmed" for e in got), "the coordinate click reached the unlabelled button")
    check(call_json("browser_click", x=99999, y=5).get("success") is False, "a point outside the viewport is refused")

    # A captcha widget too tall for any viewport screenshot: the solver refuses to photograph it
    # (its element screenshot would bypass the mask), the filled card stays on the page.
    tall = call_json("browser_navigate", url="http://127.0.0.1:8766/captcha-tall")
    check(tall.get("success") is True, "a page with a taller-than-viewport captcha loads")
    out = call_json("browser_solve_captcha")
    check(out.get("status") == "failed" and "does not fit the viewport" in str(out.get("reason")),
          "the solver refuses a widget it cannot photograph through the guarded screenshot")
    check(call_json("browser_back").get("success") is True, "back to the checkout")
    fid = processor_frame(page, processor)
    restored = page.evaluate_in_frame(T, fid, "document.getElementById('number').value", secret=False)
    print("after back the number field holds", "a value" if restored else "nothing", flush=True)
    snap = call_json("browser_snapshot")
    png, _ = vision_image()
    seen = ocr(png) if png is not None else ""
    check(png is not None and "4242424242424242" not in digits(seen) and "4242" not in seen,
          "after back/forward no card value shows, however the page came back")
    if not restored:
        with patch.object(vault_tool, "PAYMENT_FRAME_ORIGINS", vault_tool.PAYMENT_FRAME_ORIGINS | {processor}), \
                patch("approval.prompt.request_elicitation_consent", side_effect=consent):
            check(call_json("browser_vault", action="fill", handle=meta.id).get("success") is True, "filled again after back")
    call_json("browser_click", ref="@" + ref)
    call_json("browser_click", x=200, y=220)

    # The captcha, two frames down.
    check(requests.get("http://127.0.0.1:8766/state", timeout=10).json().get("result") == "pending",
          "the captcha is not solved yet")
    out = call_json("browser_solve_captcha")
    check(out.get("status") == "solved", "browser_solve_captcha solves the captcha in the nested frame")
    # (camofox-browser's snapshot leaves captcha frames out by design: the captcha reports to its origin.)
    check(requests.get("http://127.0.0.1:8766/state", timeout=10).json().get("result") == "Verification Success",
          "the captcha frame shows it was solved")
    snap = call_json("browser_snapshot")["snapshot"]

    # Pay: the processor receives the real values.
    pay = next((line.split("[", 1)[1].split("]", 1)[0] for line in snap.split("\n")
                if 'button "Pay"' in line and "[" in line), None)
    check(pay is not None, "the Pay button has a ref")
    check(call_json("browser_click", ref="@" + pay).get("success") is True, "Pay is clicked")
    deadline = time.monotonic() + 15
    paid = []
    while time.monotonic() < deadline and not paid:
        paid = [e for e in events(processor) if e["event"] == "paid"]
        time.sleep(0.3)
    check(len(paid) == 1, "the processor received the form")
    fields = paid[0]["fields"]
    check(digits(fields.get("cardnumber", "")) == CARD["card_number"] and fields.get("cvc") == CARD["cvc"]
          and fields.get("exp-date") == "12/34", "with the real card values")

    # Nothing filled is left: the screenshot is sent unmasked, and still carries no value.
    png, _ = vision_image()
    check(png is not None and "Payment received" in ocr(png), "after the submit browser_vision works as before")

    # Fail closed, a real path: the page strips the mask's style from the field while the capture runs.
    check(call_json("browser_navigate", url=shop + "/checkout-hosted").get("success") is True, "the checkout loads again")
    fid = processor_frame(page, processor)
    with patch.object(vault_tool, "PAYMENT_FRAME_ORIGINS", vault_tool.PAYMENT_FRAME_ORIGINS | {processor}), \
            patch("approval.prompt.request_elicitation_consent", side_effect=consent):
        check(call_json("browser_vault", action="fill", handle=meta.id).get("success") is True, "filled again")
    # (frame ids are per document: list the frames again rather than trust one read before the fill)
    fid = processor_frame(page, processor)
    # (the observer is the page's own code, site.py's stripMask: a callback from the isolated world
    # cannot be handed to the page's MutationObserver)
    check(page.evaluate_in_frame(T, fid, "window.wrappedJSObject.stripMask()", secret=False) == 1,
          "the page arms its mask-stripping observer")
    png, res = vision_image()
    check(png is None and res.get("error_type") == "capture_refused", "browser_vision is refused, no image sent")
    check("lost its mask" in res.get("error", ""), "and says why")
    # The checkout collapses the card frame (as after Pay): its filled fields stay attached and keep
    # losing the mask's style, but nothing of them can show: the screenshot is sent, with no value.
    page.evaluate(T, "(() => { const f = document.getElementById('card'); f.style.width = '0'; "
                     "f.style.height = '0'; return 1; })()", secret=False)
    png, res = vision_image()
    check(png is not None, f"with the filled frame collapsed browser_vision works again: {res if png is None else ''}")
    seen = ocr(png)
    check("4242424242424242" not in digits(seen) and "4242" not in seen, "and its image has no card value")
    page.evaluate(T, "(() => { const f = document.getElementById('card'); f.style.width = '700px'; "
                     "f.style.height = '680px'; return 1; })()", secret=False)
    png, res = vision_image()
    check(png is None and res.get("error_type") == "capture_refused", "shown again, the stripped field refuses the capture again")

    # The shop page (it cannot read the card frame) flashes the filled frame open and shut while
    # screenshots run: every image is refused or shows no card value.
    check(call_json("browser_navigate", url=shop + "/checkout-hosted").get("success") is True, "the checkout loads again")
    processor_frame(page, processor)
    with patch.object(vault_tool, "PAYMENT_FRAME_ORIGINS", vault_tool.PAYMENT_FRAME_ORIGINS | {processor}), \
            patch("approval.prompt.request_elicitation_consent", side_effect=consent):
        check(call_json("browser_vault", action="fill", handle=meta.id).get("success") is True, "filled again")
    # (the card frame's own app strips the mask too: only the paint is left)
    fid = processor_frame(page, processor)
    check(page.evaluate_in_frame(T, fid, "window.wrappedJSObject.stripMask()", secret=False) == 1,
          "the card frame arms its mask-stripping observer")
    page.evaluate(T, "(() => { const f = document.getElementById('card'); let open = false; window.flash = setInterval(() => "
                     "{ open = !open; f.style.width = open ? '700px' : '0'; f.style.height = open ? '680px' : '0'; }, 7); return 1; })()",
                  secret=False)
    for i in range(4):
        png, res = vision_image()
        seen = ocr(png) if png is not None else ""
        check(png is None or ("4242424242424242" not in digits(seen) and "4242" not in seen),
              f"capture {i} with the frame flashing: refused or no card value")
    page.evaluate(T, "(() => { clearInterval(window.flash); return 1; })()", secret=False)

    requests.delete(f"{bc.get_camofox_url()}/sessions/{bc.get_session(T)['user_id']}",
                    headers=bc._auth_headers(), timeout=30)


if __name__ == "__main__":
    checkout(sys.argv[2], sys.argv[3])
    print("ALL PASSED", flush=True)
