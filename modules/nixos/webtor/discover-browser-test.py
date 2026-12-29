# Discover in a real browser (headless Chromium, Playwright) against the
# VM's Webtor behind its nginx front (./native-test.nix): the three things
# a user reported (./web-ui-discover.patch).
#   1. the Watchlist: 9 saved titles of both types, none with metadata in
#      the app's database (som has no TMDB/OMDB keys), are all listed with
#      Cinemeta's names, the badge says 9, the Series tab its share;
#   2. the IMDb-rating sort orders the watchlist, the catalog and search,
#      is kept in the URL and survives a reload;
#   3. Back: Discover entered through the logo (the front redirects "/" to
#      /discover), Series tab, a series, an episode, a stream, the torrent
#      page, Save to Vault; then the page's "Back to Discover" lands on that
#      episode, Back on the series, Back on the Series grid.
# Cinemeta (the browser fetches it directly) and the indexer stream list are
# answered by the page's route stubs: no internet in the VM. The torrent is a
# real one, stored through the API before (argv: its infohash).
import asyncio, json, re, sys
from playwright.async_api import TimeoutError, async_playwright, expect

BASE = "http://localhost:8443"
INFOHASH = sys.argv[1]
OUT = sys.argv[2]

def meta(i, name, typ, rating, year, videos=None):
    m = {"id": i, "imdb_id": i, "type": typ, "name": name, "imdbRating": rating,
         "releaseInfo": year, "year": year, "poster": "", "description": name + " plot"}
    if videos is not None:
        m["videos"] = videos
    return m

NATHAN = meta("tt2297757", "Nathan for You", "series", "8.3", "2013", [
    {"id": "tt2297757:1:1", "season": 1, "episode": 1, "title": "Pilot Show", "released": "2013-02-28T00:00:00.000Z"},
    {"id": "tt2297757:1:2", "season": 1, "episode": 2, "title": "Second Show", "released": "2013-03-07T00:00:00.000Z"},
])
MOVIES = [meta("tt0000101", "Movie Low", "movie", "5.1", "2001"),
          meta("tt0000102", "Movie High", "movie", "9.1", "2002"),
          meta("tt0000103", "Movie Mid", "movie", "7.3", "2003")]
SERIES = [NATHAN] + [meta(f"tt00002{n:02d}", f"Series {n}", "series", r, "2010")
                     for n, r in [(1, "6.0"), (2, "8.9"), (3, "4.2"), (4, "7.7"), (5, "")]]
ALL = {m["id"]: m for m in MOVIES + SERIES}
MANIFEST = {"id": "com.linvo.cinemeta", "version": "3.0.14", "name": "Cinemeta",
            "resources": ["catalog", "meta"], "types": ["movie", "series"], "idPrefixes": ["tt"],
            "catalogs": [
                {"type": "movie", "id": "top", "name": "Popular", "extra": [{"name": "search"}, {"name": "skip"}]},
                {"type": "series", "id": "top", "name": "Popular", "extra": [{"name": "search"}, {"name": "skip"}]}]}

def cinemeta(path):
    if path.endswith("/manifest.json"):
        return MANIFEST
    if "/meta/" in path:
        i = path.rsplit("/", 1)[1].removesuffix(".json")
        return {"meta": ALL[i]} if i in ALL else {"meta": None}
    if "/catalog/" in path:
        typ = path.split("/catalog/", 1)[1].split("/")[0]
        src = MOVIES if typ == "movie" else SERIES
        if "skip=" in path:
            return {"metas": []}
        if "search=" in path:
            return {"metas": [m for m in src if "Movie" in m["name"] or "Series" in m["name"]]}
        return {"metas": [{k: v for k, v in m.items() if k != "videos"} for m in src]}
    return None

STREAMS = {"streams": [{"name": "bitmagnet\n1080p", "title": "Nathan.for.You.S01E02.1080p.WEB-DL",
                        "infoHash": INFOHASH}], "indexers": [{"name": "bitmagnet"}]}

log = lambda *a: print("DISCOVER-BROWSER", *a, flush=True)

async def stub(page):
    async def cm(route):
        r = cinemeta(route.request.url.split("strem.io", 1)[1].split("?", 1)[0])
        if r is None:
            await route.fulfill(status=404, body="{}")
        else:
            await route.fulfill(status=200, content_type="application/json",
                                headers={"Access-Control-Allow-Origin": "*"}, body=json.dumps(r))
    await page.route("https://v3-cinemeta.strem.io/**", cm)
    await page.route("**/discover/torznab/streams",
                     lambda route: route.fulfill(status=200, content_type="application/json", body=json.dumps(STREAMS)))
    page.on("pageerror", lambda e: log("PAGEERROR", str(e)[:300]))

# Checks wait for their condition, with a limit: no fixed pauses, no single
# look at a page that may still be the old one (only "nothing was added to
# the history" cannot be waited for: looked at twice).
def titles(page):
    return page.locator("#discover-mount .w-card-title")

async def until_names(page, want, what):
    try:
        await expect(titles(page)).to_have_text(want, use_inner_text=True, timeout=30000)
    except AssertionError as e:
        raise AssertionError(f"{what}: {await titles(page).all_inner_texts()} != {want}") from e

async def until_address(page, path, want, without=(), timeout=30000):
    """The path, the parameters of `want`, none of `without`."""
    try:
        await page.wait_for_function("""([path, want, without]) => {
            const q = new URLSearchParams(location.search);
            return location.pathname === path && without.every(k => !q.has(k))
                && Object.entries(want).every(([k, v]) => q.get(k) === v);
        }""", arg=[path, want, list(without)], timeout=timeout)
    except TimeoutError as e:
        at = await page.evaluate("location.pathname + location.search")
        raise AssertionError(f"the address stays {at!r}, not {path} with {want}, without {without}") from e

async def watchlist_and_sort(browser):
    # a phone: touch, small viewport (the user may well be on one)
    ctx = await browser.new_context(viewport={"width": 390, "height": 844}, is_mobile=True, has_touch=True)
    await ctx.add_cookies([{"name": "_stub_session", "value": "ok", "url": BASE}])
    page = await ctx.new_page()
    await stub(page)
    await page.goto(BASE + "/discover?type=movie", wait_until="domcontentloaded")
    wl = page.locator("#discover-mount button[aria-label='Watchlist']").first
    await expect(wl).to_contain_text("9", timeout=60000)
    await wl.tap()
    # every saved title, newest first, named from Cinemeta
    order = ["Series 5", "Series 4", "Series 3", "Series 2", "Series 1", "Nathan for You", "Movie Mid", "Movie High", "Movie Low"]
    await until_names(page, order, "watchlist, all")
    for tab in ("All (9)", "Series (6)", "Movie (3)"):
        await expect(page.locator("#discover-mount").get_by_role("button", name=tab, exact=True)).to_be_visible(timeout=30000)
    await page.locator("#discover-mount button", has_text="Series (6)").tap()
    await until_names(page, order[:6], "watchlist, series")
    await page.select_option("select[data-discover-sort]", "rating")
    await until_names(page, ["Series 2", "Nathan for You", "Series 4", "Series 1", "Series 3", "Series 5"], "watchlist, series, by rating")
    await until_address(page, "/discover", {"sort": "rating", "watchlist": "1", "watchlist-type": "series"})
    await page.reload(wait_until="domcontentloaded")
    await until_names(page, ["Series 2", "Nathan for You", "Series 4", "Series 1", "Series 3", "Series 5"], "after a reload")
    await expect(page.locator("select[data-discover-sort]")).to_have_value("rating", timeout=30000)
    await page.screenshot(path=f"{OUT}/watchlist-phone.png", full_page=True)
    # the catalog, by rating and back to the default order
    await page.goto(BASE + "/discover?type=movie&sort=rating", wait_until="domcontentloaded")
    await until_names(page, ["Movie High", "Movie Mid", "Movie Low"], "catalog by rating")
    await page.select_option("select[data-discover-sort]", "default")
    await until_names(page, ["Movie Low", "Movie High", "Movie Mid"], "catalog, default order")
    await until_address(page, "/discover", {}, without=["sort"])
    await page.go_back()
    await until_names(page, ["Movie High", "Movie Mid", "Movie Low"], "Back restores the sort")
    # search results
    await page.goto(BASE + "/discover?search=Show&sort=rating", wait_until="domcontentloaded")
    await until_names(page, ["Movie High", "Series 2", "Series 4", "Movie Mid", "Series 1", "Movie Low", "Series 3", "Series 5"], "search by rating")
    await ctx.close()
    log("watchlist+sort ok")

async def back_navigation(browser):
    ctx = await browser.new_context(viewport={"width": 1280, "height": 900})
    await ctx.add_cookies([{"name": "_stub_session", "value": "ok", "url": BASE}])
    page = await ctx.new_page()
    await stub(page)
    await page.goto(BASE + "/discover", wait_until="domcontentloaded")
    await expect(page.locator("#discover-mount .w-card-title").first).to_be_visible(timeout=60000)
    # the logo: "/" answered by the front's redirect to /discover. Until the
    # answer the address is "/" and the old page, with its titles, stays: the
    # answer is held back until that was seen, and the old page is marked
    answer = asyncio.Event()

    async def held(route):
        await asyncio.wait_for(answer.wait(), 60)
        await route.continue_()
    await page.route(BASE + "/", held)
    await page.evaluate("document.querySelector('#discover-mount').dataset.old = 1")
    await page.locator("a.font-logo").first.click()
    await until_address(page, "/", {})
    answer.set()
    await until_address(page, "/discover", {}, timeout=60000)
    await expect(page.locator("#discover-mount:not([data-old]) .w-card-title").first).to_be_visible(timeout=60000)
    await page.locator("#discover-mount button", has_text="Series").first.click()
    await expect(page.locator("#discover-mount .w-card-title").first).to_have_text("Nathan for You", timeout=30000)
    await until_address(page, "/discover", {"type": "series"})
    await page.locator("#discover-mount .group", has=page.locator(".w-card-title", has_text="Nathan for You")).first.click()
    dialog = page.locator("dialog[open]")
    await expect(dialog.locator("button", has_text="Second Show")).to_be_visible(timeout=30000)
    await dialog.locator("button", has_text="Second Show").click()
    row = dialog.locator("div.cursor-pointer.rounded-lg", has_text="Nathan.for.You.S01E02")
    await expect(row).to_be_visible(timeout=60000)
    await until_address(page, "/discover", {"id": "tt2297757", "season": "1", "episode": "2", "type": "series"})
    await row.click()
    await page.wait_for_url(f"**/{INFOHASH}**", timeout=120000)
    await expect(page.locator("[data-discover-back]")).to_be_visible(timeout=30000)
    depth = await page.evaluate("history.length")
    # Save to Vault: the dialog, then Store
    await page.locator("#pledge-button button").first.click()
    store = page.locator("#pledge-modal button", has_text="Store in Vault")
    await expect(store).to_be_visible(timeout=30000)
    await store.click()
    # the answer's own button: the dialog before it says "Vault" too
    done = page.locator("#pledge-modal button", has_text="Got it")
    await expect(done).to_be_visible(timeout=60000)
    await page.screenshot(path=f"{OUT}/torrent-page-after-vault.png")
    log("after vault", await page.evaluate("location.pathname + location.search"),
        (await page.locator("#pledge-modal").inner_text())[:200].replace("\n", " | "))
    assert await page.evaluate("history.length") == depth, "the vault dialogs added history entries"
    assert INFOHASH in await page.evaluate("location.pathname")
    # the success dialog closed as a user does ("Got it")
    await done.click()
    await expect(page.locator("#pledge-modal dialog[open]")).to_have_count(0, timeout=10000)
    assert await page.evaluate("history.length") == depth, "closing the vault dialog added history entries"
    # the page's own way back: the episode it came from
    await page.locator("[data-discover-back]").click()
    await page.wait_for_url("**/discover?**episode=2**", timeout=30000)
    await expect(page.locator("dialog[open]").locator("div.cursor-pointer.rounded-lg", has_text="Nathan.for.You.S01E02")).to_be_visible(timeout=60000)
    # Back: the series (its episode list)
    await page.go_back()
    await expect(page.locator("dialog[open] button", has_text="Second Show")).to_be_visible(timeout=30000)
    await until_address(page, "/discover", {"id": "tt2297757", "type": "series"}, without=["episode"])
    # Back: the Series grid, the Series tab still selected
    await page.go_back()
    await expect(page.locator("dialog[open]")).to_have_count(0, timeout=30000)
    await until_address(page, "/discover", {"type": "series"}, without=["id"])
    series_tab = page.locator("#discover-mount button", has_text="Series").first
    await expect(series_tab).to_have_class(re.compile("bg-w-cyan"), timeout=30000)
    await expect(page.locator("#discover-mount .w-card-title").first).to_have_text("Nathan for You", timeout=30000)
    await page.screenshot(path=f"{OUT}/back-on-series-grid.png")
    await ctx.close()
    log("back navigation ok")

async def main():
    async with async_playwright() as p:
        browser = await p.chromium.launch(args=["--no-sandbox"])
        await watchlist_and_sort(browser)
        await back_navigation(browser)
        await browser.close()
    log("ALL OK")

asyncio.run(main())
