"""The PDS's pages in headless Chromium (./browser-test.nix). Apps are client
metadata files this script serves on 127.0.0.1:8899, which is also where
they get their answers. Every step runs; the failed ones are listed at the
end, `BROWSER ALL OK` if there are none.
"""
import base64
import hashlib
import http.server
import json
import re
import ssl
import sys
import threading
import traceback
import urllib.error
import urllib.parse
import urllib.request

from playwright.sync_api import expect, sync_playwright

PDS = "https://pds.davhau.com"
APP = "http://127.0.0.1:8899"
LOGO = "https://cdn.example.com/logo.svg"  # answered in the browser, see step()
ODD = "x-test:/there"  # neither a web address nor an app's reversed domain
IPHONE = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15"


def client(name, **more):
    return {"client_id": f"{APP}/{name}.json", "client_name": f"App {name}",
            "redirect_uris": [f"{APP}/cb"], "grant_types": ["authorization_code", "refresh_token"],
            "response_types": ["code"], "scope": "atproto", "token_endpoint_auth_method": "none",
            "dpop_bound_access_tokens": True, "application_type": "web", **more}


CLIENTS = {
    "good": client("good", client_uri=f"{APP}/about", logo_uri=LOGO),
    "query": client("query", redirect_uris=[f"{APP}/cb?x=1"]),
    "odd": client("odd", client_uri=ODD, logo_uri=ODD),
    "elsewhere": client("elsewhere", client_uri="https://elsewhere.example.com/"),
    "oddredirect": client("oddredirect", redirect_uris=[ODD], application_type="native"),
    "native": {**client("native", redirect_uris=["localhost.app:/cb"], application_type="native"),
               "client_id": "http://app.localhost:8899/native.json"},
    # the PDS's own pages as an app (their real metadata needs a public
    # certificate)
    "pds": client("pds", redirect_uris=[f"{PDS}/app/"], scope=None),
}


class Apps(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        path = urllib.parse.urlsplit(self.path).path
        name = path[1:].removesuffix(".json")
        ctype = "text/html"
        body = b"<p>app</p>"
        if path.endswith(".json") and name in CLIENTS:
            ctype = "application/json"
            body = json.dumps({k: v for k, v in CLIENTS[name].items() if v is not None}).encode()
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *a):
        pass


threading.Thread(target=http.server.ThreadingHTTPServer(("127.0.0.1", 8899), Apps).serve_forever,
                 daemon=True).start()
tls = ssl.create_default_context()
tls.check_hostname, tls.verify_mode = False, ssl.CERT_NONE


def par(client_id, redirect=f"{APP}/cb", **more):
    challenge = base64.urlsafe_b64encode(hashlib.sha256(b"v" * 43).digest()).rstrip(b"=").decode()
    body = urllib.parse.urlencode({
        "response_type": "code", "client_id": client_id, "redirect_uri": redirect, "scope": "atproto",
        "state": "s1", "code_challenge": challenge, "code_challenge_method": "S256", **more}).encode()
    try:
        with urllib.request.urlopen(f"{PDS}/oauth/par", body, context=tls, timeout=30) as r:
            return r.status, json.load(r)
    except urllib.error.HTTPError as e:
        return e.code, json.load(e)


def request(name):
    status, out = par(f"{APP}/{name}.json")
    assert status == 201, out
    return out["request_uri"]


failed, violations = [], []


def step(what):
    def run(f):
        ctx = browser.new_context(ignore_https_errors=True, user_agent=IPHONE if "iPhone" in what else None)
        ctx.add_init_script("""addEventListener("securitypolicyviolation", (e) =>
            console.log("CSP-VIOLATION", e.effectiveDirective, e.blockedURI, e.sourceFile, location.pathname))""")
        ctx.route(re.compile(r".*/oauth/(par|token)$"), own)
        ctx.route(LOGO, lambda r: r.fulfill(
            content_type="image/svg+xml", body="<svg xmlns='http://www.w3.org/2000/svg' width='8' height='8'/>"))
        page = ctx.new_page()
        page.on("console", lambda m: print("  console:", m.text[:300], flush=True))
        page.on("console", lambda m: violations.append(m.text) if "CSP-VIOLATION" in m.text else None)
        page.set_default_timeout(20000)
        before = len(violations)
        try:
            f(page)
            if "inline" not in what:
                assert len(violations) == before, violations[before:]
            print("OK", what, flush=True)
        except Exception:
            failed.append(what)
            print("FAILED", what, page.url, flush=True)
            traceback.print_exc(file=sys.stdout)
        ctx.close()
    return run


def own(route):
    """The PDS's pages sign in as the app `pds`, see CLIENTS."""
    route.continue_(post_data=(route.request.post_data or "").replace(
        urllib.parse.quote(f"{PDS}/oauth-client-metadata.json", safe=""),
        urllib.parse.quote(f"{APP}/pds.json", safe="")))


def sign_in(page, request_uri):
    """The app's link, the login page's SSO button, the identity provider."""
    page.goto(f"{PDS}/oauth/authorize?" + urllib.parse.urlencode({"request_uri": request_uri}))
    page.get_by_role("button", name="Pocket ID").click()
    page.wait_for_url("**/app/oauth/consent?**")
    page.locator(".client-info").wait_for()


def answer(page):
    page.wait_for_url(f"{APP}/cb?**")
    return dict(urllib.parse.parse_qsl(urllib.parse.urlsplit(page.url).query))


def stub(page, pattern, change):
    """Change a JSON answer on its way to the page."""
    def handle(route):
        got = route.fetch()
        route.fulfill(response=got, json={**got.json(), **change})
    page.route(pattern, handle)


with sync_playwright() as p:
    browser = p.chromium.launch(args=["--no-sandbox", "--disable-gpu", "--disable-dev-shm-usage"])

    @step("sign-in: SSO, consent, code")
    def _(page):
        sign_in(page, request("good"))
        expect(page.locator("a.client-link")).to_have_attribute("href", f"{APP}/about")
        expect(page.locator("img.client-logo")).to_have_attribute("src", LOGO)
        page.wait_for_function("document.querySelector('img.client-logo').naturalWidth > 0")
        page.get_by_role("button", name="Authorize").click()
        got = answer(page)
        assert got["code"] and got["state"] == "s1" and got["iss"] == PDS, got

    @step("Deny returns to the app")
    def _(page):
        sign_in(page, request("good"))
        page.get_by_role("button", name="Deny").click()
        assert answer(page)["error"] == "access_denied"

    @step("server: an app's odd links are dropped")
    def _(page):
        for name in ("odd", "elsewhere"):
            with page.expect_response("**/oauth/authorize/consent?**") as got:
                sign_in(page, request(name))
            data = got.value.json()
            assert data["client_name"] == f"App {name}", data
            assert data["client_uri"] is None and data["logo_uri"] is None, data
            assert page.locator("a.client-link, img.client-logo").count() == 0
            page.context.clear_cookies()

    @step("page: an odd link is not shown")
    def _(page):
        stub(page, "**/oauth/authorize/consent?**", {"client_uri": ODD, "logo_uri": ODD})
        sign_in(page, request("good"))
        assert page.locator("a.client-link, img.client-logo").count() == 0

    @step("server: a native app's own scheme is accepted")
    def _(page):
        status, out = par("http://app.localhost:8899/native.json", "localhost.app:/cb")
        assert status == 201, (status, out)

    @step("server: odd redirect addresses are refused")
    def _(page):
        status, out = par(f"{APP}/oddredirect.json", ODD)
        assert status in (400, 401), (status, out)
        local = "http://localhost/?" + urllib.parse.urlencode({"redirect_uri": ODD, "scope": "atproto"})
        status, out = par(local, ODD)
        assert status in (400, 401), (status, out)

    def way_back(page, **params):
        got = page.request.get(f"{PDS}/oauth/authorize/redirect", max_redirects=0, params=params)
        print("  way back:", got.status, got.headers.get("location"), flush=True)
        return got.status, got.headers.get("location", "")

    def approve(page, request_uri):
        """Sign in and consent; what the link back to the app carries."""
        sign_in(page, request_uri)
        got = page.request.post(f"{PDS}/oauth/authorize/consent", data={
            "request_uri": request_uri, "approved_scopes": ["atproto"], "remember": False})
        assert got.status == 200, got.text()
        link = urllib.parse.urlsplit(got.json()["redirect_uri"])
        assert f"{link.scheme}://{link.netloc}{link.path}" == f"{PDS}/oauth/authorize/redirect", link
        return dict(urllib.parse.parse_qsl(link.query))

    @step("server: the way back takes no address from its link")
    def _(page):
        status, to = way_back(page, redirect_uri="https://elsewhere.example.com/", code="x")
        assert status == 400 and not to, (status, to)

    @step("server: the way back goes to the request's own address")
    def _(page):
        uri = request("good")
        link = approve(page, uri)
        assert set(link) == {"request_uri", "code"} and link["request_uri"] == uri, link
        status, to = way_back(page, **link, redirect_uri="https://elsewhere.example.com/", state="other",
                              response_mode="fragment")
        assert status == 303 and to.startswith(f"{APP}/cb?"), (status, to)
        assert dict(urllib.parse.parse_qsl(urllib.parse.urlsplit(to).query)) == {
            "iss": PDS, "state": "s1", "code": link["code"]}, to
        # only with this request's code, only for a request that has one
        for params in ({**link, "code": "x"}, {**link, "code": ""}, {**link, "request_uri": request("good")},
                       {**link, "request_uri": "urn:ietf:params:oauth:request_uri:none"}):
            status, to = way_back(page, **params)
            assert status == 303 and to.startswith("/app/oauth/error?"), (status, to)

    @step("server: the way back to a native app, as a fragment, to an address with a query")
    def _(page):
        for client_id, redirect, mode, sep in (
                ("http://app.localhost:8899/native.json", "localhost.app:/cb", "query", "?"),
                (f"{APP}/good.json", f"{APP}/cb", "fragment", "#"),
                (f"{APP}/query.json", f"{APP}/cb?x=1", "query", "&")):
            status, out = par(client_id, redirect, response_mode=mode)
            assert status == 201, (status, out)
            status, to = way_back(page, **approve(page, out["request_uri"]))
            assert status == 303 and to.startswith(f"{redirect}{sep}iss=") and "&state=s1&code=" in to, (status, to)
            page.context.clear_cookies()

    @step("page: an odd redirect address is not followed")
    def _(page):
        stub(page, "**/oauth/authorize/deny", {"redirect_uri": ODD})
        sign_in(page, request("good"))
        page.get_by_role("button", name="Deny").click()
        page.wait_for_url("**/app/oauth/error?**")
        page.goto(f"{PDS}/app/oauth/register-sso?" + urllib.parse.urlencode({"request_uri": request("good")}))
        page.get_by_role("button", name="Cancel").click()
        page.wait_for_url("**/app/oauth/error?**")

    @step("iPhone cookie page")
    def _(page):
        page.goto(f"{PDS}/oauth/authorize?" + urllib.parse.urlencode({"request_uri": request("good")}))
        page.wait_for_url("**/app/oauth/login?**")
        page.get_by_role("button", name="Pocket ID").wait_for()

    @step("pages without a session")
    def _(page):
        for path in ("/", "/app/login", "/app/oauth/register", "/app/oauth/register-password",
                     "/app/oauth/error?error=x", "/app/verify", "/app/reset-password",
                     "/app/request-passkey-recovery"):
            page.goto(PDS + path, wait_until="networkidle")
            assert page.locator("body").inner_text().strip(), path
        page.goto(PDS + "/")
        expect(page.locator("#hostname")).to_have_text("pds.davhau.com")

    @step("a sign-in that cannot start is shown, not repeated")
    def _(page):
        tries = []

        def refuse(route):
            tries.append(1)
            route.fulfill(status=500, json={"error": "server_error", "error_description": "No sign-in now"})
        page.route("**/oauth/par", refuse)
        page.goto(f"{PDS}/app/login")
        for n in (1, 2):
            expect(page.locator(".login-page .message.error")).to_have_text("No sign-in now")
            page.wait_for_timeout(1000)
            assert len(tries) == n, len(tries)
            if n == 1:
                page.get_by_role("button", name="Retry").click()
        page.unroute("**/oauth/par")
        page.get_by_role("button", name="Retry").click()
        page.get_by_role("button", name="Pocket ID").wait_for()

    @step("account pages")
    def _(page):
        page.goto(f"{PDS}/app/login")  # goes on to the sign-in by itself
        page.get_by_role("button", name="Pocket ID").click()
        page.wait_for_url("**/app/oauth/consent?**")
        page.get_by_role("button", name="Authorize").click()
        page.wait_for_url(re.compile(r".*/app/(dashboard|settings)"))
        for path in ("settings", "security", "sessions", "connected-apps", "app-passwords", "invite-codes",
                     "comms", "repo", "controllers", "did-document", "admin", "about"):
            page.goto(f"{PDS}/app/{path}", wait_until="networkidle")
            assert page.url.endswith(f"/app/{path}"), page.url
            expect(page.locator("body")).to_contain_text("dave.davhau.com")

    @step("the policy stops an inline script")
    def _(page):
        page.goto(f"{PDS}/app/oauth/error?error=x")
        page.evaluate("""() => { const s = document.createElement("script");
            s.textContent = "window.ran = true"; document.head.append(s) }""")
        assert page.evaluate("window.ran") is None

    browser.close()

print("BROWSER FAILED: " + "; ".join(failed) if failed else "BROWSER ALL OK")
sys.exit(bool(failed))
