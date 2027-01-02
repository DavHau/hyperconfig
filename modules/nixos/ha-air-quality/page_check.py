"""The page "Air quality" in a real browser against a throwaway Home Assistant.

page_check.py URL STATS.json OUTDIR: signs up the first user, imports the
statistics ({"rows": {entity: [[start, mean, min, max], ...]}}), opens the
page at phone and desktop width in the dark theme, writes pictures and
prints what the charts hold as JSON. Exits 1 on an error card, a request to
another host or a chart that stays empty. Used by ./test.nix, and by hand
with a copy of real data.
"""

import asyncio
import json
import sys
import time
import urllib.parse
import urllib.request
from datetime import UTC, datetime

from playwright.async_api import async_playwright

URL, STATS, OUT = sys.argv[1].rstrip("/"), sys.argv[2], sys.argv[3]
SIZES = {"phone": (412, 915), "desktop": (1600, 1000)}


def post(path, data, form=False, token=None):
    body = urllib.parse.urlencode(data) if form else json.dumps(data)
    kind = "application/x-www-form-urlencoded" if form else "application/json"
    headers = {"Content-Type": kind}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    req = urllib.request.Request(URL + path, body.encode(), headers)
    with urllib.request.urlopen(req, timeout=30) as r:
        return json.load(r)


IMPORT = """async (rows) => {
  const { conn } = await window.hassConnection;
  for (const [id, list] of Object.entries(rows))
    for (let i = 0; i < list.length; i += 2000)
      await conn.sendMessagePromise({
        type: "recorder/import_statistics",
        metadata: { has_mean: true, mean_type: 1, has_sum: false, name: null, source: "recorder",
          statistic_id: id, unit_class: null,
          unit_of_measurement: id.includes("index") ? "AQI" : "μg/m³" },
        stats: list.slice(i, i + 2000).map(([t, mean, min, max]) =>
          ({ start: new Date(t * 1000).toISOString(), mean, min, max })),
      });
}"""

# the cards sit in nested shadow roots
CARDS = """() => {
  const found = [], errors = [];
  const walk = (root) => {
    for (const el of root.querySelectorAll("*")) {
      const tag = el.tagName.toLowerCase();
      if (tag === "plotly-graph") found.push(el);
      if (/^hui-(error|warning)/.test(tag)) errors.push(tag);
      if (el.shadowRoot) walk(el.shadowRoot);
    }
  };
  walk(document);
  return { errors, charts: found.map((el) => {
    const plot = el.contentEl;
    const message = getComputedStyle(el.errorMsgEl).display === "none" ? "" : el.errorMsgEl.innerText;
    if (!plot?._fullLayout) return { message, ready: false };
    return {
      message, ready: !!plot.querySelector(".scatterlayer .js-line"),
      title: el.titleEl.innerText,
      width: el.offsetWidth,
      range: plot.layout.yaxis.range,
      faults: plot.layout.shapes.filter((s) => s.xref === "x").length,
      bands: plot.layout.shapes.filter((s) => s.xref === "paper").map((s) => [s.y0, s.y1, s.fillcolor]),
      traces: plot.data.map((t) => ({ name: t.name, x: [...t.x].map((x) => +new Date(x)), y: [...t.y] })),
    };
  }) };
}"""


async def main():
    with open(STATS) as f:
        rows = json.load(f)["rows"]
    user = {
        "client_id": URL + "/",
        "name": "test",
        "username": "test",
        "password": "test-test",
        "language": "en",
    }
    code = post("/api/onboarding/users", user)["auth_code"]
    tokens = post(
        "/auth/token",
        {"grant_type": "authorization_code", "code": code, "client_id": URL + "/"},
        form=True,
    )
    # until every step is done the frontend only shows the onboarding
    for step in ("core_config", "analytics"):
        post(f"/api/onboarding/{step}", {}, token=tokens["access_token"])
    client = {"client_id": URL + "/", "redirect_uri": URL + "/"}
    post("/api/onboarding/integration", client, token=tokens["access_token"])
    tokens |= {
        "hassUrl": URL,
        "clientId": URL + "/",
        "expires": int(time.time() * 1000) + 1_700_000,
    }
    problems = []
    result = {}
    async with async_playwright() as p:
        browser = await p.chromium.launch(args=["--no-sandbox"])
        imported = False
        for size, (width, height) in SIZES.items():
            page = await browser.new_page(
                has_touch=size == "phone",
                is_mobile=size == "phone",
                viewport={"width": width, "height": height},
                device_scale_factor=2 if size == "phone" else 1,
                color_scheme="dark",
                timezone_id="Asia/Bangkok",
            )
            hosts = set()
            page.on("request", lambda r, h=hosts: h.add(urllib.parse.urlsplit(r.url).netloc))
            page.on("pageerror", lambda e: problems.append(f"page error: {e}"))
            await page.add_init_script(
                f"localStorage.hassTokens ??= {json.dumps(json.dumps(tokens))}"
            )
            if not imported:
                await page.goto(URL + "/profile")
                await page.wait_for_function("window.hassConnection")
                await page.evaluate(IMPORT, rows)
                # HA asks once whether another port or address works
                confirm = page.get_by_role("button", name="Confirm")
                if await confirm.count():
                    await confirm.first.click()
                # the recorder writes them in the background
                await asyncio.sleep(1)
                imported = True
            began = time.monotonic()
            await page.goto(URL + "/air-quality/charts")
            state = {}
            while time.monotonic() - began < 90:
                state = await page.evaluate(CARDS)
                charts = state["charts"]
                if len(charts) == 4 and all(c["ready"] for c in charts):
                    break
                await asyncio.sleep(0.25)
            else:
                problems.append(f"{size}: charts not drawn: {str(state)[:800]}")
            took = round(time.monotonic() - began, 1)
            await asyncio.sleep(1)
            await page.screenshot(path=f"{OUT}/{size}-top.png")
            # the numbers of one point, as a finger or the mouse asks for them
            box = await page.locator("plotly-graph").first.bounding_box()
            x, y = box["x"] + box["width"] * 0.6, box["y"] + box["height"] * 0.6
            if size == "phone":
                # the card shows them while a finger is held
                cdp = await page.context.new_cdp_session(page)

                async def touch(kind, at):
                    points = [] if at is None else [{"x": x, "y": at}]
                    await cdp.send("Input.dispatchTouchEvent", {"type": kind, "touchPoints": points})

                await touch("touchStart", y)
                await asyncio.sleep(0.6)
                await touch("touchEnd", None)
            else:
                await page.mouse.move(x, y)
            await asyncio.sleep(1)
            hover = await page.locator("plotly-graph .hoverlayer .legendtext").all_text_contents()
            if not any("peak" in text for text in hover):
                problems.append(f"{size}: no numbers for a point: {hover}")
            await page.screenshot(path=f"{OUT}/{size}-hover.png")
            if size == "phone":
                # a finger that starts on a chart still scrolls the page
                await touch("touchStart", y)
                for step in range(1, 16):
                    await touch("touchMove", y - 10 * step)
                await touch("touchEnd", None)
                await asyncio.sleep(1)
                moved = box["y"] - (await page.locator("plotly-graph").first.bounding_box())["y"]
                if moved < 80:
                    problems.append(f"phone: the page moved {moved} px under a finger on a chart")
            # the page scrolls inside itself: one tall window shows all of it
            await page.set_viewport_size({"width": width, "height": 1900 if size == "phone" else 1100})
            await asyncio.sleep(2)
            await page.screenshot(path=f"{OUT}/{size}.png")
            state = await page.evaluate(CARDS)
            problems += [f"{size}: {e}" for e in state["errors"]]
            problems += [f"{size}: {c['message']}" for c in state["charts"] if c["message"]]
            others = {h for h in hosts if h and h != urllib.parse.urlsplit(URL).netloc}
            problems += [f"{size}: request to {h}" for h in sorted(others)]
            dashboards = await page.evaluate("""async () => (await (await window.hassConnection).conn
              .sendMessagePromise({ type: "lovelace/dashboards/list" })).map((d) => [d.url_path, d.mode])""")
            resources = await page.evaluate("""async () => (await (await window.hassConnection).conn
              .sendMessagePromise({ type: "lovelace/info" })).resource_mode""")
            saved = await page.evaluate("""async (title) => {
              const { conn } = await window.hassConnection;
              const at = { url_path: "map" }, config = { title, views: [] };
              await conn.sendMessagePromise({ type: "lovelace/config/save", ...at, config });
              return (await conn.sendMessagePromise({ type: "lovelace/config", ...at, force: true })).title;
            }""", size)
            result[size] = {"dashboards": dashboards, "resources": resources, "saved": saved, "seconds": took, "hover": hover, "charts": state["charts"]}
            await page.close()
        await browser.close()
    now = datetime.now(UTC).isoformat()
    print(json.dumps({"at": now, "problems": problems, "sizes": result}))
    return 1 if problems else 0


sys.exit(asyncio.run(main()))
