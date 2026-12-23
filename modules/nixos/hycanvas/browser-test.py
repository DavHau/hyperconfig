# ./test.nix's browser part: headless Chromium (Playwright) through the real
# virtual host, on a desktop and as a phone with touch. A first visit lands
# in a workspace without a login; a new design opens in the editor and is
# there after a reload; signing out, or losing the session cookies, leads
# back to the same workspace; another browser gets another one. The assistant
# makes a deck with a generated picture and adds one (test.nix's fake providers).
import asyncio
import re
import sys

from playwright.async_api import Error, async_playwright, expect

BASE = sys.argv[1]
OUT = sys.argv[2]


async def me(page):
    return await page.evaluate("fetch('/api/v1/me').then(r => r.json()).then(u => u.id)")


async def signed_in(page):
    """The guest page is done and the app is back (it reloads in between)."""
    for _ in range(300):
        try:
            if await me(page):
                return
        except Error:  # the page navigated away under the call
            pass
        await page.wait_for_timeout(200)
    raise AssertionError("no session: " + page.url)


async def designs(page):
    return await page.evaluate("""async () => {
        const ws = await (await fetch('/api/v1/workspaces')).json();
        const l = await (await fetch(`/api/v1/workspaces/${ws[0].id}/designs`)).json();
        return (Array.isArray(l) ? l : l.items).map(d => d.id);
    }""")


async def enter(page, path="/"):
    await page.goto(BASE + path)
    await page.wait_for_url(re.compile(r"/dashboard"), timeout=90000)
    await expect(page.locator("input[type=password]")).to_have_count(0)


async def visit(browser, name, **device):
    ctx = await browser.new_context(**device)
    page = await ctx.new_page()
    errors = []
    page.on("pageerror", lambda e: errors.append(str(e)))
    await enter(page)
    user = await me(page)
    await page.screenshot(path=f"{OUT}/{name}-dashboard.png")

    await page.goto(BASE + "/new/?kind=design")
    await page.wait_for_url(re.compile(r"/editor"), timeout=90000)
    await expect(page.locator("canvas").first).to_be_visible(timeout=90000)
    ids = await designs(page)
    assert len(ids) == 1, ids
    await page.reload()
    await expect(page.locator("canvas").first).to_be_visible(timeout=90000)
    await page.screenshot(path=f"{OUT}/{name}-editor.png")
    # the page fits the screen
    assert await page.evaluate("document.documentElement.scrollWidth <= window.innerWidth + 1")

    # a lost session (cookies expired) on a deep link: same workspace
    await ctx.clear_cookies()
    await page.goto(BASE + "/settings/")
    await signed_in(page)
    await expect(page).to_have_url(re.compile(r"/settings"))
    assert await me(page) == user, "another account after losing the cookies"
    assert not errors, errors
    print(f"{name}: ok")
    return ctx, page, user, ids[0]


async def pictures(page, design):
    """URLs of the generated pictures in the saved design."""
    return await page.evaluate("""async id => {
        const f = await (await fetch(`/api/v1/designs/${id}/file`)).json();
        return f.pages.flatMap(p => p.children).filter(n => n.type === 'image')
            .map(n => f.assets.find(a => a.id === n.source.assetId)?.url);
    }""", design)


async def saved_pictures(page, design, count):
    for _ in range(150):
        urls = await pictures(page, design)
        if len(urls) == count:
            break
        await page.wait_for_timeout(200)
    assert len(urls) == count and all(u and "/assets/" in u for u in urls), urls


async def assistant(page):
    """A brief becomes a deck with a picture; the chat adds another one."""
    await page.goto(BASE + "/new/?kind=presentation")
    await page.wait_for_url(re.compile(r"/editor.*id="), timeout=90000)
    design = re.search(r"[?&]id=([^&]+)", page.url).group(1)
    await page.goto(f"{BASE}/editor/?id={design}&ai=Make+a+deck+on+bicycles")
    try:
        generate = page.get_by_role("button", name="Generate with this outline")
        await expect(generate).to_be_visible(timeout=90000)
        await expect(page.get_by_text("This provider is text-only")).to_have_count(0)
        async with page.expect_response(re.compile(r"/ai/image$"), timeout=90000) as made:
            await generate.click()
        assert (await made.value).status == 200, await (await made.value).text()
        await saved_pictures(page, design, 1)
        await page.screenshot(path=f"{OUT}/deck.png")

        # only this one asks whether the provider can make images
        chat = page.get_by_placeholder("Ask anything")
        await expect(chat).to_be_enabled(timeout=30000)
        await chat.fill("Add a picture of a lighthouse")
        async with page.expect_response(re.compile(r"/ai/image$"), timeout=90000) as made:
            await chat.press("Enter")
        assert (await made.value).status == 200, await (await made.value).text()
        await saved_pictures(page, design, 2)
    finally:
        await page.screenshot(path=f"{OUT}/assistant.png")
    print("assistant, a deck with pictures: ok")


async def main():
    async with async_playwright() as p:
        browser = await p.chromium.launch(args=["--ignore-certificate-errors", "--no-sandbox"])
        ctx, page, user, design = await visit(browser, "desktop", viewport={"width": 1280, "height": 800})

        await assistant(page)

        # "Sign out" ends on the login route, inside the app
        await enter(page, "/dashboard/")
        await page.wait_for_load_state("networkidle")
        await page.get_by_role("button", name="Account", exact=True).click()
        async with page.expect_response(re.compile("/auth/login"), timeout=90000):
            await page.get_by_role("button", name="Sign out").click()
        await page.wait_for_url(re.compile(r"/dashboard"), timeout=90000)
        await signed_in(page)
        assert await me(page) == user, "another account after signing out"
        print("sign out: ok")

        _, phone, other, _ = await visit(browser, "phone", **p.devices["iPhone 13"])
        assert other != user
        st = await phone.evaluate("id => fetch(`/api/v1/designs/${id}/file`).then(r => r.status)", design)
        assert st in (403, 404), f"another guest's design answers {st}"
        print("isolation: ok")
        await browser.close()


asyncio.run(main())
