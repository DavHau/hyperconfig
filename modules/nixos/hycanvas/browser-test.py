# ./test.nix's browser part: headless Chromium (Playwright) through the real
# virtual host, on a desktop and as a phone with touch. A first visit lands
# in a workspace without a login; a new design opens in the editor and is
# there after a reload; signing out, or losing the session cookies, leads
# back to the same workspace; another browser gets another one.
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


async def main():
    async with async_playwright() as p:
        browser = await p.chromium.launch(args=["--ignore-certificate-errors", "--no-sandbox"])
        ctx, page, user, design = await visit(browser, "desktop", viewport={"width": 1280, "height": 800})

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
