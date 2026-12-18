# Behaviour check for ./prefs.nix: Dave's Firefox offers and performs local Thai->English translation on late-rendering pages.
"""Behaviour check for ./prefs.nix: Firefox offers Thai->English page
translation on a page whose Thai text renders late (a single-page shop),
and translates it on-device.

usage: check.py FIREFOX GECKODRIVER PREFS_JSON FIXTURE_JSON
FIXTURE_JSON: {collection: [{record, path}]}, Mozilla's Remote Settings
records for th->en and the Bergamot engine with their attachments in the
Nix store (./th-en-records.json). They are seeded into each fresh profile,
so the check needs no network (the build sandbox has none).

Pages, served locally:
- static.html: Thai from the start; offered, then translated to English.
- late.html: no lang attribute, Thai inserted 8 s after load. Stock prefs:
  the sample is empty, the page counts as English, the button stays hidden
  (the shopee.co.th bug). Our prefs: offered as Thai, then translated.
"""

import functools
import http.server
import json
import os
import sys
import tempfile
import threading
import time

from selenium import webdriver
from selenium.webdriver.firefox.options import Options
from selenium.webdriver.firefox.service import Service

FIREFOX, GECKODRIVER, PREFS_JSON, FIXTURE_JSON = sys.argv[1:5]
PREFS = json.load(open(PREFS_JSON))
FIXTURE = json.load(open(FIXTURE_JSON))
# Marionette's automation prefs switch translations off (Firefox's
# chrome/remote/content/shared/RecommendedPreferences.sys.mjs); a normal
# Firefox has them on by default (browser/app/profile/firefox.js). OFFLINE also
# keeps Firefox off the network on a builder without a sandbox: Remote
# Settings (would sync the model list) and region lookup go nowhere.
OFFLINE = {
    "browser.translations.enable": True,
    "services.settings.server": "http://127.0.0.1:1/v1",
    "browser.region.network.url": "",
    "browser.region.update.enabled": False,
}

THAI = "ร้านค้าออนไลน์ที่ดีที่สุดในประเทศไทย สินค้าคุณภาพดี ราคาถูก จัดส่งฟรีทั่วประเทศ ลดราคาพิเศษสำหรับสมาชิกใหม่ "
PARAS = "".join(f"<p>{THAI} สินค้าหมายเลข {i}</p>" for i in range(20))
PAGES = {
    "static.html": f"<!doctype html><html lang='th'><head><meta charset='utf-8'></head><body>{PARAS}</body></html>",
    "late.html": (
        "<!doctype html><html dir='ltr'><head><meta charset='utf-8'><title>Shop</title></head>"
        "<body><div id=main></div><script>setTimeout(() => {"
        f"document.getElementById('main').innerHTML = {json.dumps(PARAS)};"
        "}, 8000);</script></body></html>"
    ),
}

SEED_JS = """
const [fixture, done] = arguments;
const { RemoteSettings } = ChromeUtils.importESModule(
  "resource://services-settings/remote-settings.sys.mjs"
);
(async () => {
  for (const [name, entries] of Object.entries(fixture)) {
    const client = RemoteSettings(name);
    const records = entries.map(e => e.record);
    const ts = Math.max(...records.map(r => r.last_modified));
    await client.db.importChanges({}, ts, records, { clear: true });
    for (const e of entries) {
      const bytes = await IOUtils.read(e.path);
      await client.db.saveAttachment(e.record.id, { record: e.record, blob: new Blob([bytes]) });
    }
    // Drops anything Translations cached from the empty collection.
    await client.emit("sync", { data: { current: records, created: records, updated: [], deleted: [] } });
  }
})().then(() => done("ok"), e => done("seed failed: " + e));
"""

STATE_JS = """
const win = Services.wm.getMostRecentWindow("navigator:browser");
const browser = win.gBrowser.selectedBrowser;
const actor = browser.browsingContext.currentWindowGlobal.getActor("Translations");
const s = actor.languageState;
const d = s.detectedLanguages;
return {
  buttonHidden: win.document.getElementById("translations-button").hidden,
  docLangTag: d && d.docLangTag,
  userLangTag: d && d.userLangTag,
  supported: d && d.isDocLangTagSupported,
  translated: s.hasVisibleChange,
  error: s.error ? String(s.error) : null,
};
"""

TRANSLATE_JS = """
const win = Services.wm.getMostRecentWindow("navigator:browser");
const actor = win.gBrowser.selectedBrowser.browsingContext.currentWindowGlobal.getActor("Translations");
actor.translate({ sourceLanguage: "th", targetLanguage: "en" }, false);
"""


class QuietHandler(http.server.SimpleHTTPRequestHandler):
    def log_message(self, format, *args):
        pass


def serve(root):
    handler = functools.partial(QuietHandler, directory=root)
    httpd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    return httpd.server_address[1]


def thai_share(text):
    letters = [c for c in text if c.isalpha()]
    return sum("\u0e00" <= c <= "\u0e7f" for c in letters) / max(1, len(letters))


def poll(driver, until, timeout, step=0.5):
    """Evaluate STATE_JS until `until(state)` holds or `timeout` s pass."""
    deadline = time.monotonic() + timeout
    while True:
        state = driver.execute_script(STATE_JS)
        if until(state) or time.monotonic() > deadline:
            return state
        time.sleep(step)


def page_text(driver):
    driver.set_context("content")
    try:
        return driver.execute_script("return document.body.innerText")
    finally:
        driver.set_context("chrome")


def run(port, page, prefs, translate):
    options = Options()
    options.binary_location = FIREFOX
    options.add_argument("-headless")
    for key, value in {**OFFLINE, **prefs}.items():
        options.set_preference(key, value)
    driver = webdriver.Firefox(options=options, service=Service(GECKODRIVER, log_output=os.devnull))
    try:
        driver.set_script_timeout(120)
        driver.set_context("chrome")
        seeded = driver.execute_async_script(SEED_JS, FIXTURE)
        if seeded != "ok":
            return {"error": seeded}, None
        driver.set_context("content")
        loaded = time.monotonic()
        driver.get(f"http://127.0.0.1:{port}/{page}")
        driver.set_context("chrome")
        state = poll(driver, offered, 30)
        if not offered(state):
            # Not offered (the control): wait >= 20 s, well after the Thai text
            # arrived (8 s) and the longest retry window (~14 s), and prove
            # the Thai text is on the page, so a later re-check would show.
            time.sleep(max(0, loaded + 20 - time.monotonic()))
            state = driver.execute_script(STATE_JS)
            state["thaiShareOnPage"] = round(thai_share(page_text(driver)), 2)
        text = None
        if translate and offered(state):
            driver.execute_script(TRANSLATE_JS)
            deadline = time.monotonic() + 180
            while True:
                text = page_text(driver)
                state = driver.execute_script(STATE_JS)
                if state["error"] or time.monotonic() > deadline:
                    break
                if state["translated"] and thai_share(text) < 0.05:
                    break
                time.sleep(1)
        return state, text
    finally:
        driver.quit()


def offered(state):
    return (
        not state.get("buttonHidden", True)
        and state.get("docLangTag") == "th"
        and state.get("userLangTag") == "en"
        and bool(state.get("supported"))
    )


def main():
    os.environ["MOZ_REMOTE_ALLOW_SYSTEM_ACCESS"] = "1"
    root = tempfile.mkdtemp()
    for name, html in PAGES.items():
        with open(os.path.join(root, name), "w", encoding="utf-8") as f:
            f.write(html)
    port = serve(root)
    # Firefox's defaults plus nothing of ours.
    stock = {}
    failures = []

    def expect(name, page, prefs, want_offer, translate=False):
        state, text = run(port, page, prefs, translate)
        ok = offered(state) == want_offer
        if not want_offer:
            ok = ok and state.get("thaiShareOnPage", 0) > 0.5
        if translate:
            share = thai_share(text or "")
            english = "thailand" in (text or "").lower()
            print(f"     translated text: {(text or '')[:160]!r} (Thai share {share:.2f})")
            ok = ok and state.get("translated") and share < 0.05 and english
        print(f"{'ok  ' if ok else 'FAIL'} {name}: {state}")
        if not ok:
            failures.append(name)

    expect("static Thai page, our prefs: offered and translated", "static.html", PREFS, True, True)
    # The control proves the late page reproduces the bug (the Thai text is
    # there, nothing re-checks), so the next line tests the prefs and not a
    # lucky timing.
    expect("late Thai page, stock prefs: not offered (the bug)", "late.html", stock, False)
    expect("late Thai page, our prefs: offered and translated", "late.html", PREFS, True, True)

    if failures:
        print(f"firefox-translations check failed: {', '.join(failures)}")
        sys.exit(1)
    print("firefox-translations check passed")


main()
