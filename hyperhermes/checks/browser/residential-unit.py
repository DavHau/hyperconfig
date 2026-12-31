"""Unit checks of the camofox plugin's residential and block handling (camofox_extras.py), no
browser: hermes' own interpreter, the built plugin, a stubbed Camofox client and a fake navigate
handler that answers a block page on the direct egress and the real page through the proxy.

  python3 residential-unit.py <plugin dir>

Covers: the ccTLD -> country map (uk -> gb, generic .io/.eu), the block detector (whole-title
phrases only, body markers on small pages only, 403/451), navigate(country) on and off, UK -> gb and
a bad country, the automatic switch of a task's own context (once per host, ccTLD and default
country, per host: other hosts go back to the direct context and its tab, HERMES_RESIDENTIAL_AUTO=0,
the hourly cap), no switch for the shared profile (also a child after browser_context shared), an
explicit country, a vault-filled task, a site's 5xx, a reset on a local name; a reset on or no
answer from a public name switches; a failed retry goes back to direct (402: out of traffic, no further switches);
an unmanaged throwaway identity switches; the cold-start 500 retry, the error texts with the last
URL, the captcha texts (IP distrusted, solver crash without store paths), and the schema with/without
the proxy.
Exits 1 on the first failed check; every check prints a PASS/FAIL line.
"""
import importlib
import importlib.util
import json
import os
import sys
import tempfile
import types

plugin_dir = sys.argv[1]
os.environ.setdefault("HERMES_HOME", tempfile.mkdtemp())
spec = importlib.util.spec_from_file_location("camoplug", os.path.join(plugin_dir, "__init__.py"),
                                              submodule_search_locations=[plugin_dir])
assert spec is not None and spec.loader is not None
pkg = importlib.util.module_from_spec(spec)
sys.modules["camoplug"] = pkg
spec.loader.exec_module(pkg)
client = importlib.import_module("camoplug.camofox_client")
x = importlib.import_module("camoplug.camofox_extras")
schemas = importlib.import_module("camoplug.camofox_schemas")


def check(cond, what):
    print(("PASS " if cond else "FAIL ") + what, flush=True)
    if not cond:
        sys.exit(1)


# ---- stubbed client: sessions in a dict, no server ----
sessions = {}
deleted = []
isolated = {"on": False}


def get_session(task_id):
    s = sessions.get(task_id)
    if s is None:
        profile = "hermes_prof"
        uid = client.task_user_id(profile, task_id) if isolated["on"] else profile
        s = sessions[task_id] = {"user_id": uid, "tab_id": None, "session_key": f"task_{task_id}",
                                 "managed": True, "profile_user_id": profile}
    return s


x._client_get_session = get_session  # under the plugin's egress-keeping wrapper
client.task_contexts_enabled = lambda cfg=None: True
client.peek_session = lambda task_id: sessions.get(task_id)
client.delete_context = lambda uid: deleted.append(uid)
client._adopt_existing_tab = lambda s: s
client._isolated_by_default = lambda: isolated["on"]

calls = []
fail500 = {"n": 0}
proxy_error = {"text": ""}


def fake_navigate(args, task_id=None, **_):
    """Direct: a Cloudflare page for /blocked*, 500 for /error*; through the proxy: the page."""
    s = client.get_session(task_id)
    s["tab_id"] = "t1"
    url = args["url"]
    calls.append((s["user_id"], url))
    if fail500["n"]:
        fail500["n"] -= 1
        return json.dumps({"success": False, "error": "Navigation failed: HTTP 500: error: Internal server error"})
    residential = "-residential-" in s["user_id"]
    if residential and proxy_error["text"]:
        return json.dumps({"success": False, "error": proxy_error["text"]})
    if "/reset" in url and not residential:
        return json.dumps({"success": False, "error": "Navigation failed: HTTP 502: The site could not be reached: the "
                           "connection failed (net_reset). Nothing loaded; ...; code: network_error"})
    if "/silent" in url and not residential:
        return json.dumps({"success": False, "error": "Navigation failed: HTTP 502: The site could not be reached: the "
                           "connection failed (no_answer): it accepted no connection ...; code: network_error"})
    if "/slow" in url and not residential:
        return json.dumps({"success": False, "error": "Navigation failed: HTTP 502: The site could not be reached: the "
                           "connection failed (net_timeout). ...; code: network_error"})
    if "/refused" in url and not residential:
        return json.dumps({"success": False, "error": "Navigation failed: HTTP 502: The site could not be reached: the "
                           "connection failed (connection_refused). ...; code: network_error"})
    if "/error" in url and not residential:
        return json.dumps({"success": False, "error": "Navigation failed: HTTP 502: error: Destination server "
                           "returned HTTP 500; code: destination_unavailable"})
    if "/blocked" in url and (not residential or "/blocked-everywhere" in url):
        return json.dumps({"success": True, "url": url, "title": "Just a moment...", "http_status": 403,
                           "snapshot": "- heading \"Performing security verification\"", "element_count": 3})
    return json.dumps({"success": True, "url": url, "title": "Shop", "http_status": 200,
                       "snapshot": "- link \"Products\" [e1]", "element_count": 30})


def nav(task, **args):
    out = json.loads(x.navigate(fake_navigate, args, task_id=task))
    print(f"--- navigate({json.dumps(args)}) [{task}] -> {json.dumps(out)[:400]}", flush=True)
    return out


# ---- country map and detector ----
check(x.country_for_url("https://booking.thaihonda.co.th/x") == "th", "co.th -> th")
check(x.country_for_url("https://www.example.com.tw/") == "tw", "com.tw -> tw")
check(x.country_for_url("https://shop.example.co.uk/") == "gb", "co.uk -> gb")
os.environ.pop("RESIDENTIAL_PROXY_COUNTRY", None)
check(x.country_for_url("https://addin.io/") == "sg", "generic .io -> default sg")
check(x.country_for_url("https://europa.eu/") == "sg" and x.country_for_url("https://x.ac/") == "sg",
      "generic .eu/.ac -> default sg")
check(x._GENERIC_TLDS == frozenset("io co ai me tv cc ly fm gg to sh so ws eu su ac".split()),
      "the generic TLDs are web_extract's set")
check(x.country_for_url("https://example.com/") == "sg", ".com -> default sg")
os.environ["RESIDENTIAL_PROXY_COUNTRY"] = "DE"
check(x.country_for_url("https://example.com/") == "de", "RESIDENTIAL_PROXY_COUNTRY sets the default")
os.environ.pop("RESIDENTIAL_PROXY_COUNTRY")
check(x.detect_block({"title": "Just a moment..."}) == "Just a moment...", "Cloudflare title is a block")
check(x.detect_block({"title": "Attention Required! | Cloudflare"}) is not None, "Attention Required is a block")
check(x.detect_block({"title": "Shop", "snapshot": "Please verify you are human", "element_count": 4}) == "Shop",
      "a small page saying 'verify you are human' is a block")
check(x.detect_block({"title": "News", "snapshot": "article about unusual traffic", "element_count": 400}) is None,
      "a large page mentioning the phrase is not")
check(x.detect_block({"title": "Shop"}, 403) == "HTTP 403 (Shop)", "an HTTP 403 document is a block")
for t in ("Security Checkup", "Security check-in | Airline", "Access denied (film) - Wikipedia",
          "Blocked: the novel", "Bot verification API - docs", "Human verification services for shops"):
    check(x.detect_block({"title": t}) is None, f"title {t!r} is not a block")
for t in ("Access Denied | Site", "Access denied", "Forbidden", "Just a moment...", "Security Check",
          "Attention Required! | Cloudflare", "Sorry, you have been blocked"):
    check(x.detect_block({"title": t}) is not None, f"title {t!r} is a block")
check(x.detect_block({"title": "Doc", "snapshot": "about DataDome " + "text " * 1000, "element_count": 5}) is None,
      "a long text page with few refs mentioning a marker is not a block")
check(x.detect_block({"title": "Doc", "snapshot": "unusual traffic"}) is None,
      "no element_count (snapshot failed): body markers do not count")
check(x.detect_block({"title": "Shop"}, 200) is None, "a normal page is not")

# ---- schema ----
os.environ.pop("RESIDENTIAL_PROXY_URL", None)
check("country" not in x.navigate_schema(schemas.BROWSER_NAVIGATE)["parameters"]["properties"],
      "no proxy: browser_navigate has no country")
os.environ["RESIDENTIAL_PROXY_URL"] = "http://127.0.0.1:8768"
sch = x.navigate_schema(schemas.BROWSER_NAVIGATE)
check("country" in sch["parameters"]["properties"] and "country" not in schemas.BROWSER_NAVIGATE["parameters"]["properties"],
      "with the proxy: country is offered (on a copy)")
check(not hasattr(x, "BROWSER_RESIDENTIAL"), "browser_residential is gone")

# ---- country on/off in the shared profile (a top-level session) ----
T = "top"
r = nav(T, url="http://site.test/plain")
check(r["egress"] == "direct" and "blocked" not in r, "direct by default")
r = nav(T, url="http://site.test/plain", country="us")
check(r["egress"] == "residential US" and sessions[T]["user_id"].endswith("-residential-us"), "country=us -> proxy")
check("-task-" in sessions[T]["user_id"], "the residential context is the task's own")
r = nav(T, url="http://site.test/other")
check(r["egress"] == "residential US", "omitted country keeps the egress")
# the client drops a top-level session's entry after a turn: the egress must survive
sessions.pop(T)
r = nav(T, url="http://site.test/next-turn")
check(r["egress"] == "residential US", "the egress survives the session entry's drop (next turn)")
sessions.pop(T)
check(client.get_session(T)["user_id"].endswith("-residential-us"), "any tool's fresh session entry is on the egress")
r = nav(T, url="http://site.test/plain", country="usa")
check(r.get("success") is False and "two-letter" in r["error"], "a bad country is refused")
r = nav(T, url="http://site.test/plain", country="off")
check(r["egress"] == "direct" and sessions[T]["user_id"] == "hermes_prof", "country=off -> direct, the profile again")
check(any(u.endswith("-residential-us") for u in deleted), "off deleted the residential context")

# ---- the shared profile on a block page: no switch, blocked + next ----
r = nav(T, url="https://www.addin.co.th/blocked")
check(r["egress"] == "direct" and r.get("blocked") == "Just a moment...", "shared profile: blocked, no switch")
check('country="TH"' in r["next"] and "owner" in r["next"], "next names browser_navigate(country=TH)")
check("http_status" not in r, "http_status is not shown")

# ---- a child's own context: automatic switch ----
isolated["on"] = True
C = "child-1"
calls.clear()
r = nav(C, url="https://booking.thaihonda.co.th/blocked")
check(r["egress"] == "residential TH" and "blocked" not in r and r["title"] == "Shop",
      "child: block page -> switched to TH and loaded")
check("residential proxy by itself" in r.get("note", ""), "the note says so")
check(len(calls) == 2, "one extra navigation")
r = nav(C, url="https://booking.thaihonda.co.th/blocked-everywhere")
check(r["egress"] == "residential TH" and r.get("blocked") and 'country="' in r["next"] and "other exit" in r["next"],
      "already residential: blocked + next suggests one other exit")
r = nav(C, url="https://booking.thaihonda.co.th/blocked", country="off")
check(r["egress"] == "direct" and r.get("blocked"), "after an explicit off, the same host is not switched again")

C2 = "child-2"
r = nav(C2, url="https://example.com/error")
check(r["egress"] == "direct" and r.get("success") is False and "note" not in r,
      "child: a site's 5xx (destination_unavailable) is an outage: no switch")
r = nav(C2, url="https://example.com/refused")
check(r["egress"] == "direct" and "note" not in r, "child: a refused connection: no switch")
r = nav(C2, url="http://nas/reset")
check(r["egress"] == "direct" and "note" not in r, "child: a reset on a single-label name: no switch")
r = nav(C2, url="http://printer.lan/reset")
check(r["egress"] == "direct" and "note" not in r, "child: a reset on a .lan name: no switch")
r = nav(C2, url="http://intranet.lan/blocked")
check(r["egress"] == "direct" and r.get("blocked") and "note" not in r,
      "child: a block page on a local name: no switch (its URL never goes to the provider)")
r = nav(C2, url="https://example.com/reset")
check(r["egress"] == "residential SG" and r.get("success") is True and "connection reset" in r.get("note", ""),
      "child: a reset on a public name -> switched to SG (default)")
r = nav("child-silent", url="https://info.example.go.th/silent")
check(r["egress"] == "residential TH" and r.get("success") is True and "no answer from the site" in r.get("note", ""),
      "child: a public site that never answers -> switched to its country")
r = nav("child-silent-lan", url="http://printer.lan/silent")
check(r["egress"] == "direct" and "note" not in r and "next" not in r, "child: no answer from a .lan name: no switch")
r = nav("child-slow", url="https://slow.example.go.th/slow")
check(r["egress"] == "direct" and "note" not in r and "next" not in r, "child: a timeout: no switch")
isolated["on"] = False
r = nav("top-silent", url="https://info.example.go.th/silent")
check(r["egress"] == "direct" and 'country="TH"' in r["next"] and "note" not in r,
      "shared profile: a site that never answers: no switch, next names country=TH")
isolated["on"] = True
r = nav("child-silent-fleet", url="http://machine.d/silent")
check(r["egress"] == "direct" and "note" not in r and "next" not in r, "child: a machine of ours that is off: no switch")
posts = []


def failing_post(text):
    def post(path, body=None, timeout=None):
        posts.append(path)
        resp = x.requests.Response()
        resp.status_code, resp._content = 502, text
        raise x.requests.HTTPError("502", response=resp)
    return post


real_post = client.post
for text, want in ((b'{"error": "the connection failed (no_answer): ...", "code": "network_error"}', 1),
                   (b'{"error": "tab create timed out after 30000ms"}', 2)):
    posts.clear()
    client.post = failing_post(text)
    try:
        client.create_tab({})
    except x.requests.HTTPError:
        pass
    check(len(posts) == want, f"a new tab's failed POST is sent {want}x: {text.decode()[:50]}")
client.post = real_post
# A failed auto retry on one .co.th host keeps the TH context another auto-routed .co.th host uses.
CK = "child-keep"
r = nav(CK, url="https://b.example.co.th/blocked")
check(r["egress"] == "residential TH", "keep: first .co.th host switched to TH")
th_uid = sessions[CK]["user_id"]
proxy_error["text"] = "Navigation failed: HTTP 502: The site could not be reached: the proxy failed; code: network_error"
r = nav(CK, url="https://c.example.co.th/blocked")
proxy_error["text"] = ""
check(r["egress"] == "direct" and "retry failed too" in r.get("note", "") and th_uid not in deleted,
      "keep: a failed retry on a second .co.th host leaves the shared TH context alone")
r = nav(CK, url="https://b.example.co.th/blocked")
check(r["egress"] == "residential TH" and r.get("success") and not r.get("blocked"),
      "keep: the first host still loads through TH")
C3 = "child-3"
os.environ["HERMES_RESIDENTIAL_AUTO"] = "0"
r = nav(C3, url="https://example.com/blocked")
check(r["egress"] == "direct" and r.get("blocked") and "next" in r, "HERMES_RESIDENTIAL_AUTO=0: no switch")
os.environ.pop("HERMES_RESIDENTIAL_AUTO")
os.environ.pop("RESIDENTIAL_PROXY_URL")
C4 = "child-4"
r = nav(C4, url="https://example.com/blocked")
check("egress" not in r and r.get("blocked") and "no residential proxy" in r["next"], "no proxy: blocked, no switch")
r = nav(C4, url="https://example.com/x", country="us")
check(r.get("success") is False and "does not have" in r["error"], "no proxy: country refused")
os.environ["RESIDENTIAL_PROXY_URL"] = "http://127.0.0.1:8768"

# ---- the switch is per host ----
P = "child-perhost"
r = nav(P, url="https://a.example.com/plain")
direct_uid = sessions[P]["user_id"]
check(r["egress"] == "direct" and "-task-" in direct_uid, "per host: starts direct in the child's own context")
r = nav(P, url="https://b.example.co.th/blocked")
check(r["egress"] == "residential TH" and "not carried over" in r["note"]
      and 'browser_navigate(url="https://b.example.co.th/blocked", country="off")' in r["note"],
      "per host: B's block page -> TH; the note says what is not carried over and names the URL")
calls.clear()
r = nav(P, url="https://a.example.com/again")
check(r["egress"] == "direct" and sessions[P]["user_id"] == direct_uid and calls[0][0] == direct_uid,
      "per host: back on A -> the direct context again")
check(sessions[P]["tab_id"] == "t1" and not any(u == direct_uid for u in deleted),
      "per host: the direct context was kept (its tab, not deleted)")
r = nav(P, url="https://b.example.co.th/blocked")
check(r["egress"] == "residential TH" and "blocked" not in r, "per host: B again -> its residential context")
r = nav(P, url="https://b.example.co.th/x", country="off")
check(r["egress"] == "direct" and any(u.endswith("-residential-th") for u in deleted), "per host: off deletes it")

# ---- no switch: explicit country, a child in the shared profile, a vault fill ----
E = "child-explicit"
r = nav(E, url="https://x.example.com/blocked", country="de")
check(r["egress"] == "residential DE" and "note" not in r, "explicit country: no auto note")
r = nav(E, url="https://y.example.com/blocked-everywhere")
check(r["egress"] == "residential DE" and r.get("blocked") and "other exit" in r["next"],
      "explicit country stays task-wide on another host; a block there is reported")
r = nav(E, url="https://z.example.com/blocked", country="uk")
check(r["egress"] == "residential GB" and sessions[E]["user_id"].endswith("-residential-gb"), "country=UK -> gb")
r = nav(E, url="https://z.example.com/blocked", country="off")
check(r["egress"] == "direct" and r.get("blocked") and "note" not in r,
      "explicit off: a block page is reported, not auto-switched (the off is explicit)")

S = "child-shared"
x.browser_context("shared", task_id=S)
check(sessions[S]["user_id"] == "hermes_prof", "browser_context(shared) puts the child on the profile")
r = nav(S, url="https://www.addin.co.th/blocked")
check(r["egress"] == "direct" and r.get("blocked") and "note" not in r, "a child in the shared profile: no switch")

V = "child-vault"
nav(V, url="https://login.example.com/plain")


class FakeBackend:
    def evaluate(self, task_id, expression, *, secret):
        return "ok"

    def evaluate_in_frame(self, task_id, frame_id, expression, *, secret):
        return "ok"


x._make_page_backend = FakeBackend
vb = x.vault.make_page_backend()
vb.evaluate(V, "1", secret=False)
check(not x._task_state(V)["vault_used"], "a plain evaluate does not mark the task")
vb.evaluate(V, "fill()", secret=True)
check(x._task_state(V)["vault_used"], "a vault secret fill marks the task")
r = nav(V, url="https://login.example.com/blocked")
check(r["egress"] == "direct" and r.get("blocked") and "logged in" in r["next"] and "unless the user asked" in r["next"],
      "a vault-filled task: no switch; next says a logged-in task does not move")

# ---- an unmanaged throwaway identity switches ----
U = "unmanaged"
sessions[U] = {"user_id": "hermes_abcdef0123", "tab_id": None, "session_key": "task_u", "managed": False,
               "profile_user_id": "hermes_abcdef0123"}
r = nav(U, url="https://shop.example.com/blocked")
check(r["egress"] == "residential SG" and sessions[U]["user_id"].startswith("hermes_abcdef0123-task-"),
      "an unmanaged identity (no saved logins) switches, on a residential context of its own")

# ---- a failed retry goes back to direct ----
F = "child-fail"
proxy_error["text"] = ("Navigation failed: HTTP 502: The site could not be reached: the proxy failed "
                       "(proxy_bad_gateway). ...; code: network_error")
r = nav(F, url="https://fail.example.com/blocked")
check(r["egress"] == "direct" and r.get("blocked") == "Just a moment..." and r["title"] == "Just a moment..."
      and "the residential retry failed too" in r["note"] and "back on the direct egress" in r["note"]
      and "other exit" in r["next"], "a failed retry: back to direct, the direct result, blocked + next")
F2 = "child-fail-402"
proxy_error["text"] = ("Navigation failed: HTTP 502: The site could not be reached: the proxy failed "
                       "(proxy_payment_required). ...; code: network_error")
r = nav(F2, url="https://fail2.example.com/blocked")
check(r["egress"] == "direct" and "out of paid traffic" in r["next"] and "do not retry" in r["next"],
      "402 on the retry: next says the proxy is out of traffic")
proxy_error["text"] = ""
calls.clear()
r = nav("child-after-402", url="https://fail3.example.com/blocked")
check(r["egress"] == "direct" and len(calls) == 1 and "out of paid traffic" in r["next"],
      "after a 402 no automatic switch for an hour")
x._exhausted_until = 0.0

# ---- the hourly cap ----
x._auto_times.clear()
x.AUTO_PER_HOUR = 1
nav("cap-1", url="https://cap1.example.com/blocked")
r = nav("cap-2", url="https://cap2.example.com/blocked")
check(r["egress"] == "direct" and "used up for this hour" in r["next"], "past the hourly cap: no switch, said so")
r = nav("cap-2", url="https://cap2.example.com/blocked", country="th")
check(r["egress"] == "residential TH", "an explicit country is not capped")
x.AUTO_PER_HOUR = 60
x._auto_times.clear()

# ---- cold-start 500 ----
fail500["n"] = 1
calls.clear()
r = nav("child-5", url="https://example.com/plain")
check(r.get("success") is True and len(calls) == 2, "a bare 500 is retried once")
fail500["n"] = 2
r = nav("child-5", url="https://example.com/plain")
check(r.get("success") is False, "a second 500 is reported")

# ---- error texts ----
wrapped = x.with_hints(lambda args, **kw: client.tool_error("No browser session. Call browser_navigate first.")
                       if hasattr(client, "tool_error") else json.dumps({"error": client.NO_SESSION_ERROR}))
r = json.loads(wrapped({}, task_id=C))
check('browser_navigate(url="https://booking.thaihonda.co.th/blocked")' in r["error"], "no session: names the last URL")
r = json.loads(wrapped({}, task_id="never"))
check("subagents and scheduled jobs" in r["error"], "never navigated: explains task contexts")
gone = x.with_hints(lambda args, **kw: json.dumps({"error": "The browser tab is gone (the Camofox server reaped it "
                                                           "or restarted). Call browser_navigate to open the page again."}))
r = json.loads(gone({}, task_id=C))
check("booking.thaihonda.co.th" in r["error"] and "refs" in r["error"], "tab gone: names the last URL")

# ---- captcha texts ----
s = client.get_session("cap")
reason, nxt = x._captcha_advice("no_captcha", "No interactive captcha widget detected within 9000ms; turnstile code is "
                                "loaded but drew no widget — the challenge may be invisible", s, "https://shop.co.th/")
check("distrusted" in nxt and 'country="TH"' in nxt, "turnstile drew no widget -> IP distrusted, country call")
reason, nxt = x._captcha_advice("failed", "Failed to execute the animated captcha solver: Command failed: "
                                "/nix/store/abc-captchakraken/bin/python -m captchakraken.cli", s, "")
check("do not retry" in nxt and "/nix/store" not in reason + nxt, "solver crash: no retry, no store path")
reason, nxt = x._captcha_advice("no_captcha", "No interactive captcha widget detected within 9000ms (no vendor captcha "
                                "code loaded on this page)", s, "")
check("invisible reCAPTCHA" in nxt, "no vendor code: the old advice")


class Resp:
    status_code = 503

    def json(self):
        return {"error": "solver busy"}


def boom(*a, **k):
    raise x.requests.HTTPError("503 Server Error: for url: http://127.0.0.1:9377/tabs/t1/solve-captcha", response=Resp())


s["tab_id"] = "t1"
client.post = boom
r = json.loads(x.browser_solve_captcha(task_id="cap"))
check("solver busy" in r["error"] and "127.0.0.1" not in r["error"], "solve failure: the server's reason, no camofox URL")
print("ALL PASSED", flush=True)
