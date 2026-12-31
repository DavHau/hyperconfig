"""Offline check of web_extract's residential fallback (hyperhermes
modules/browser/web-extract) and of hermes-web-extract-country.patch.

Runs in the patched hermes venv. The plugin's worker interpreter is a
wrapper around ./shim.py (the extraction interpreter running the real
fetch.py, its "direct" fetches sent to the stub as well), and ./stub.py
stands in for the sites and the residential proxy; argv: plugin dir,
wrapper, stub port, stub log.
"""
import asyncio
import importlib.util
import json
import logging
import os
import sys
import time

plugin_dir, wrapper, port, stub_log = sys.argv[1:5]
PROXY = f"http://127.0.0.1:{port}"
os.environ.pop("RESIDENTIAL_PROXY_COUNTRY", None)

spec = importlib.util.spec_from_file_location("web_local_extract", os.path.join(plugin_dir, "__init__.py"),
                                              submodule_search_locations=[plugin_dir])
le = importlib.util.module_from_spec(spec)
sys.modules["web_local_extract"] = le
spec.loader.exec_module(le)
assert le.PYTHON == wrapper, le.PYTHON

records = []
silent = getattr(le, "_silent", {})  # host -> until: the sites that answer only through the proxy


class Keep(logging.Handler):
    def emit(self, record):
        records.append(record.getMessage())


logging.getLogger("web_local_extract").addHandler(Keep())
logging.getLogger("web_local_extract").setLevel(logging.INFO)

failures = []


def check(name, cond, detail=""):
    print(("ok   " if cond else "FAIL ") + name + ("" if cond else f": {detail}"))
    if not cond:
        failures.append(name)


def requests_log():
    try:
        with open(stub_log) as f:
            lines = f.read().splitlines()
    except FileNotFoundError:
        lines = []
    open(stub_log, "w").close()
    return lines


def env(proxy=True, auto=None):
    for k in ("RESIDENTIAL_PROXY_URL", "HERMES_RESIDENTIAL_AUTO"):
        os.environ.pop(k, None)
    if proxy:
        os.environ["RESIDENTIAL_PROXY_URL"] = PROXY
    if auto is not None:
        os.environ["HERMES_RESIDENTIAL_AUTO"] = auto


def reset():
    le._auto_times.clear()
    le._exhausted_until = 0.0
    silent.clear()
    requests_log()
    records.clear()


provider = le.LocalExtractProvider()


def extract(url, **kw):
    return asyncio.run(provider.extract([url], **kw))[0]


# ---- country choice and SERP detection (pure functions) ----
for url, cc in [("https://shop.co.th/x", "TH"), ("https://www.ruten.com.tw/", "TW"), ("https://bbc.co.uk/", "GB"),
                ("https://imot.bg/", "BG"), ("https://x.io/", "SG"), ("https://y.ai/", "SG"), ("https://z.com/", "SG"),
                ("https://w.de/", "DE"), ("https://v.co/", "SG"), ("http://1.2.3.4/", "SG")]:
    check(f"auto_country {url} -> {cc}", le.auto_country(url) == cc, le.auto_country(url))
os.environ["RESIDENTIAL_PROXY_COUNTRY"] = "us"
check("auto_country falls back to RESIDENTIAL_PROXY_COUNTRY", le.auto_country("https://z.com/") == "US")
os.environ.pop("RESIDENTIAL_PROXY_COUNTRY")
for url, serp in [("https://html.duckduckgo.com/html/?q=a", True), ("https://duckduckgo.com/?q=a", True),
                  ("https://www.google.com/search?q=a", True), ("https://www.google.co.th/search?q=a", True),
                  ("https://www.bing.com/search?q=a", True), ("https://search.brave.com/search?q=a", True),
                  ("https://yandex.ru/search/?text=a", True), ("https://www.baidu.com/s?wd=a", True),
                  ("https://www.google.com/maps", False), ("https://docs.google.com/search", False),
                  ("https://www.bing.com/", False), ("https://example.com/search", False)]:
    check(f"is_serp {url} = {serp}", le.is_serp(url) == serp)

# ---- the provider capability ----
env(proxy=False)
check("no country capability without a proxy", provider.supports_extract_country() is False)
env(proxy=True)
check("country capability with the proxy", provider.supports_extract_country() is True)

# ---- block -> one proxied retry, ccTLD country, sticky per task, prefix ----
reset()
r = extract("http://blocked.co.th/a", task_id="task-1")
log = requests_log()
sess = le.residential_session("task-1", "TH")
check("blocked: retried through the proxy with the ccTLD country and the task's session",
      log == ["direct blocked.co.th/a", "direct blocked.co.th/a", f"proxy th-session-{sess} blocked.co.th/a"], log)
check("blocked: content carries the residential note",
      not r.get("error") and r["content"].startswith(
          "(Blocked from this host's IP; fetched through the residential proxy, exit TH.)\n\n")
      and f"via residential th-session-{sess}" in r["content"], r)
check("blocked: one accounting log line", any(m.startswith("local-extract: residential auto blocked.co.th TH ")
                                              and "bytes" in m for m in records), records)
r = extract("http://forbidden.example.com/", task_id="task-2")
log = requests_log()
check("plain 403 on a generic TLD: retried with the default country SG",
      log[-1] == f"proxy sg-session-{le.residential_session('task-2', 'SG')} forbidden.example.com/"
      and r["content"].startswith("(Blocked from this host's IP; fetched through the residential proxy, exit SG.)"),
      (log, r))
r = extract("http://forbidden.example.com/")
log = requests_log()
check("without a task id: a per-process session",
      log[-1] == f"proxy sg-session-{le.residential_session(le._PROCESS_TASK, 'SG')} forbidden.example.com/", log)

# ---- no retry: SERP, 404, 429 ----
reset()
r = extract("http://html.duckduckgo.com/html/?q=x")
log = requests_log()
check("SERP: never through the proxy", not any(l.startswith("proxy") for l in log), log)
check("SERP: error points at web_search", "Use web_search" in r["error"] and "do not retry" in r["error"], r)
r = extract("http://www.google.com/search?q=x")
check("google /search: web_search hint, no proxy",
      "Use web_search" in r["error"] and not any(l.startswith("proxy") for l in requests_log()), r)
r = extract("http://missing.co.th/x")
log = requests_log()
check("404: no retry", log == ["direct missing.co.th/x"] and "Not found (HTTP 404)" in r["error"], (log, r))
r = extract("http://busy.example.net/")
log = requests_log()
check("429: no retry", log == ["direct busy.example.net/"] and "HTTP 429" in r["error"], (log, r))

# ---- a CDN's bare 503 is no block (F1) ----
reset()
r = extract("http://down.example.com/")
log = requests_log()
check("503 behind Cloudflare, plain body: no proxy retry, says the site failed",
      not any(l.startswith("proxy") for l in log) and "The site failed (HTTP 503)" in r["error"]
      and "bot protection" not in r["error"], (log, r))

# ---- the proxy's own refusal is not a site block (F3) ----
reset()
r = extract("http://fenced.example.com/")
log = requests_log()
check("auto retry, proxy answers 403 itself: names the proxy, not the site",
      any(l.startswith(("connect sg-", "proxy sg-")) for l in log) and "residential proxy" in r["error"]
      and "Target Not Allowed" in r["error"] and "blocks more than the IP" not in r["error"], (log, r))
r = extract("http://open.example.org:8080/", country="JP")
check("country, proxy 403 (port): names the proxy",
      "residential proxy could not reach" in r["error"] and "Port Not Allowed" in r["error"]
      and "bot protection" not in r["error"], r)
r = extract("https://open.example.org/", country="JP")
log = requests_log()
check("country, https CONNECT 403: names the proxy",
      any(l.startswith("connect jp") for l in log) and "residential proxy could not reach" in r["error"]
      and "403" in r["error"], (log, r))
r = extract("https://broke.co.uk/", country="JP")
check("country, https CONNECT 402: traffic used up", "used up" in r["error"], r)
le._exhausted_until = 0.0

# ---- blocked both ways ----
reset()
r = extract("http://wall.de/")
log = requests_log()
# one proxied fetch.py run: its plain fetch and the (stand-in) browser retry
check("blocked through the proxy too: one proxied run, exit DE",
      log[2:] == [f"proxy de-session-{le.residential_session(le._PROCESS_TASK, 'DE')} wall.de/"] * 2, log)
check("blocked both ways: says so, next browser_navigate, no web_extract retry",
      "from this host's IP and through the residential proxy (DE)" in r["error"]
      and "browser_navigate" in r["error"] and "Do not retry web_extract" in r["error"]
      and "Both attempts failed" not in r["error"], r)

# ---- 402: latch ----
reset()
r = extract("http://broke.co.uk/")
check("402: passes on 'do not retry; tell the user', then a next step",
      "used up" in r["error"] and "tell the user" in r["error"]
      and r["error"].endswith(f"Next: {le.BROWSER_NEXT}, or another source."), r)
requests_log()
r = extract("http://blocked.co.th/b")
log = requests_log()
check("402 latch: no proxy for the next block", not any(l.startswith("proxy") for l in log), log)
check("402 latch: error says the traffic is used up", "used up" in r["error"] and "browser_navigate" in r["error"], r)
r = extract("http://open.example.org/", country="JP")
check("402 latch: country requests refused too", "used up" in r["error"] and not requests_log(), r)

# ---- hourly cap ----
reset()
le.AUTO_PER_HOUR = 1
extract("http://blocked.co.th/c")
requests_log()
r = extract("http://blocked.co.th/d")
log = requests_log()
check("hourly cap: second block not retried", not any(l.startswith("proxy") for l in log), log)
check("hourly cap: error names the cap and country=\"TH\"",
      "used up for this hour" in r["error"] and 'country="TH"' in r["error"], r)
le.AUTO_PER_HOUR = 60

# ---- time budget ----
reset()
saved = le.TIMEOUT, le.AUTO_MIN_LEFT
le.TIMEOUT, le.AUTO_MIN_LEFT = 25, 30
r = extract("http://blocked.co.th/e")
log = requests_log()
le.TIMEOUT, le.AUTO_MIN_LEFT = saved
check("too little time left: no retry, says so",
      not any(l.startswith("proxy") for l in log) and "Too little" in r["error"] and 'country="TH"' in r["error"],
      (log, r))

# ---- opt-out and no proxy ----
reset()
env(proxy=True, auto="0")
r = extract("http://blocked.co.th/f")
log = requests_log()
check("opt-out: no automatic retry", not any(l.startswith("proxy") for l in log), log)
check("opt-out: error offers country=\"TH\" and the browser",
      'web_extract(urls, country="TH")' in r["error"] and "browser_navigate" in r["error"], r)
check("opt-out: one sentence for both attempts",
      "(plain fetch and headless browser)" in r["error"] and "Both attempts failed" not in r["error"], r)
r = extract("http://open.example.org/", country="jp", task_id="t9")
log = requests_log()
check("opt-out: the country parameter still works",
      log == [f"proxy jp-session-{le.residential_session('t9', 'JP')} open.example.org/"]
      and r["content"].startswith("(Fetched through the residential proxy, exit JP.)"), (log, r))
env(proxy=False)
r = extract("http://blocked.co.th/g")
check("no proxy on the host: next step browser_navigate, no country",
      "browser_navigate" in r["error"] and "country" not in r["error"] and not any(
          l.startswith("proxy") for l in requests_log()), r)
r = extract("http://open.example.org/", country="JP")
check("no proxy on the host: country refused", "no residential proxy" in r["error"], r)
env(proxy=True)

# ---- a site that does not answer this host at all ----


def timed(url, **kw):
    t0 = time.monotonic()
    r = extract(url, **kw)
    return r, requests_log(), time.monotonic() - t0


reset()
th = le.residential_session("t-s", "TH")
r, log, took = timed("https://mute.co.th/a", task_id="t-s")
check("silent: no TLS handshake: retried through the proxy, exit TH",
      log == ["direct mute.co.th/a", "connect th-session-%s mute.co.th:443" % th, f"proxy th-session-{th} mute.co.th/a"]
      and f"via residential th-session-{th}" in r["content"], (log, r))
check("silent: the whole call stays well under 30 s", took < 20, took)
check("silent: the note says why, and what to do in the terminal",
      r["content"].startswith("(This site does not answer this host directly") and "--connect-timeout 10" in r["content"]
      and "no --retry" in r["content"] and "-U th:" in r["content"], r["content"][:400])
r, log, took = timed("https://mute.co.th/b", task_id="t-s")
check("silent: the host's next URL goes to the proxy at once",
      took < 8 and not any(l.startswith("direct") for l in log) and log[-1].endswith(" mute.co.th/b")
      and not r.get("error"), (took, log, r))
check("silent: both runs count against the hourly cap", len(le._auto_times) == 2, le._auto_times)
until = silent.get("mute.co.th", 0)
check("silent: use does not prolong the memory", 3540 < until - time.monotonic() < 3600 - took, until)
os.environ["HERMES_RESIDENTIAL_AUTO"] = "0"
r, log, took = timed("https://mute.co.th/c")
check("silent, off switch: no proxy, not for a remembered host either", log == ["direct mute.co.th/c"], log)
check("silent, off switch: the error names country=, curl's limits and not the browser",
      'country="TH"' in r["error"] and "--connect-timeout 10" in r["error"] and "browser_navigate" not in r["error"], r)
os.environ.pop("HERMES_RESIDENTIAL_AUTO")
le.AUTO_PER_HOUR = 2
r, log, took = timed("https://mute.co.th/d")
check("silent, hourly cap: no proxy, said so",
      log == ["direct mute.co.th/d"] and "used up for this hour" in r["error"], (log, r))
le.AUTO_PER_HOUR = 60
silent["mute.co.th"] = time.monotonic() - 1
r, log, took = timed("https://mute.co.th/e")
check("silent: the memory expires, the direct way is tried again",
      log[0] == "direct mute.co.th/e" and log[-1].startswith("proxy th-") and "mute.co.th" in silent, log)

reset()
r, log, took = timed("http://unreachable.co.th/a", task_id="t-s")
check("silent: no TCP connection: retried through the proxy, exit TH, quickly",
      log == ["direct unreachable.co.th/a", f"proxy th-session-{th} unreachable.co.th/a"] and not r.get("error")
      and took < 20, (took, log, r))
r, log, took = timed("http://unreachable-dead.co.th/")
check("silent, both routes dead: clear error, nothing remembered",
      len(log) == 2 and log[1].startswith("connect th-") and "Both routes failed" in r["error"]
      and "do not resend" in r["error"] and "unreachable-dead.co.th" not in silent, (log, r))
for u in ("http://unreachable-hang.co.th/", "https://mute-hang.co.th/"):
    r, log, took = timed(u)
    check(f"silent, the proxy hangs too ({u}): clear error in under 30 s",
          took < 28 and log[-1].startswith("connect th-") and "Both routes failed" in r["error"]
          and "-hang" not in str(list(silent)), (took, log, r))
silent["unreachable-dead.co.th"] = silent["back.co.th"] = time.monotonic() + 100
r, log, took = timed("http://back.co.th/")
check("remembered, but the proxy fails: the direct way is tried after all, and the host forgotten",
      [l.split()[0] for l in log] == ["connect", "direct"] and not r.get("error") and "back.co.th" not in silent, (log, r))
r, log, took = timed("http://unreachable-dead.co.th/")
check("remembered, both routes dead: each tried once, says so",
      [l.split()[0] for l in log] == ["connect", "direct"] and "Both routes failed" in r["error"]
      and "unreachable-dead.co.th" not in silent, (log, r))
r, log, took = timed("http://unreachable-zip.co.th/a.zip")
check("silent, a file: the advice is the proxy, not a direct curl",
      "Unsupported content type" in r["error"] and "curl -o" not in r["error"] and "-U th:" in r["error"], r)
for u in ("http://unreachable-serp.co.th/", "http://toserp.example.com/"):
    r, log, took = timed(u)
    check(f"a redirect to a search page ({u}): not through the proxy, web_search hint",
          not any(l.startswith(("proxy", "connect")) and "google" in l for l in log) and "Use web_search" in r["error"]
          and "www.google.com" in r["error"], (log, r))
r, log, took = timed("https://mute-gone.co.th/")
check("silent, 404 through the proxy: says so, remembered (the site answered)",
      "Not found (HTTP 404)" in r["error"] and "mute-gone.co.th" in silent, (log, r))
r, log, took = timed("https://mute-big.co.th/")
check("silent: the 5 MB cap holds, no advice to curl it directly",
      "5 MB limit" in r["error"] and "curl -o" not in r["error"], r)
r, log, took = timed("http://moved.example.com/")
check("silent behind a redirect: the silent host's country, that host remembered",
      log[:2] == ["direct moved.example.com/", "direct mute-moved.co.th/"] and any(l.startswith("proxy th-") for l in log)
      and "exit TH" in r["content"], (log, r))
check("silent behind a redirect: the redirecting host is not remembered",
      "moved.example.com" not in silent and "mute-moved.co.th" in silent, list(silent))

silent["mute.co.th"], saved, le.TIMEOUT = time.monotonic() + 100, le.TIMEOUT, le.AUTO_MIN_LEFT - 5
r, log, took = timed("https://mute.co.th/g")
le.TIMEOUT = saved
check("remembered, too little time left: no paid run", not any(l.startswith(("proxy", "connect")) for l in log), (log, r))

reset()
r, log, took = timed("http://slow.co.th/a")
check("slow: a site that connects and sends its page late is not retried",
      log == ["direct slow.co.th/a"] and not r.get("error") and took > 13 and not silent, (took, log, r))

reset()
remember = getattr(le, "_remember_silent", lambda host: None)
saved, le.SILENT_MAX = getattr(le, "SILENT_MAX", 0), 2
for h in ("a.th", "b.th", "c.th"):
    remember(h)
check("silent: the memory is bounded, the oldest goes", list(silent) == ["b.th", "c.th"], list(silent))
le.SILENT_MAX = saved
remember("www.google.com")
r, log, took = timed("http://www.google.com/search?q=x")
check("silent: a search page never goes through the proxy", "Use web_search" in r["error"]
      and not any(l.startswith("proxy") for l in log), (log, r))
env(proxy=False)
r, log, took = timed("https://mute.co.th/f")
check("silent, no proxy on the host: next step without country or browser",
      log == ["direct mute.co.th/f"] and "country" not in r["error"] and "browser_navigate" not in r["error"]
      and "--connect-timeout 10" in r["error"], (log, r))
env(proxy=True)

# ---- country forces the proxy, caps ----
reset()
r = extract("http://open.example.org/", country="FR")
log = requests_log()
check("country: only through the proxy, no direct attempt",
      len(log) == 1 and log[0].startswith("proxy fr-session-"), log)
r = extract("http://big.example.com/", country="FR")
check("through the proxy: 5 MB cap", "5 MB limit" in r.get("error", ""), r)
r = extract("http://big.example.com/")
check("direct: 25 MB cap unchanged", not r.get("error"), r.get("error"))
requests_log()
r = extract("http://open.example.org/", country="FRA")
check("country: bad code refused", "two-letter" in r["error"], r)
r = extract("http://html.duckduckgo.com/html/?q=x", country="US")
check("country on a SERP: refused, web_search hint", "Use web_search" in r["error"] and not requests_log(), r)

# ---- plugin registers no web_extract_residential ----


class Ctx:
    def __init__(self):
        self.tools, self.providers = [], []

    def register_tool(self, **kw):
        self.tools.append(kw["name"])

    def register_web_search_provider(self, p):
        self.providers.append(p.name)


ctx = Ctx()
le.register(ctx)
check("plugin: provider only, no web_extract_residential", ctx.providers == ["local-extract"] and not ctx.tools,
      (ctx.providers, ctx.tools))

# ---- core patch ----
from agent import web_search_registry as wsr  # noqa: E402
from tools import web_tools, web_tools_extract as wte  # noqa: E402
from tools.registry import registry  # noqa: E402
from tools.code_execution_tool import _TOOL_DOC_LINES, generate_hermes_tools_module  # noqa: E402

wsr.register_provider(provider)


def schema_props():
    defs = registry.get_definitions({"web_extract"}, quiet=True)
    return defs[0]["function"]["parameters"]["properties"] if defs else None


env(proxy=True)
props = schema_props()
check("schema: country offered with a supporting provider", props is not None and "country" in props, props)
env(proxy=False)
props = schema_props()
check("schema: no country without the capability", props is not None and "country" not in props, props)
env(proxy=True)


class Recorder:
    name = "recorder"
    seen = []

    async def extract(self, urls, **kw):
        Recorder.seen.append(kw)
        return [{"url": u, "title": "t", "content": f"page {u} {kw.get('country')}"} for u in urls]


class Narrow:
    name = "narrow"

    async def extract(self, urls, format=None):
        return [{"url": u, "title": "t", "content": "narrow"} for u in urls]


async def core():
    u = f"https://cache-test.example/{os.getpid()}"
    await wte._extract_safe_urls(Recorder(), [u], "markdown")
    await wte._extract_safe_urls(Recorder(), [u], "markdown")
    await wte._extract_safe_urls(Recorder(), [u], "markdown", country="TH", task_id="tk")
    await wte._extract_safe_urls(Recorder(), [u], "markdown", country="TH", task_id="tk")
    narrow = await wte._extract_safe_urls(Narrow(), ["https://n.example/"], "markdown", country="TH")
    return narrow


narrow = asyncio.run(core())
seen = Recorder.seen
check("core: a plain fetch is cached (second call is a hit)", len(seen) == 3, seen)
check("core: country fetches skip the cache and pass country + task_id",
      seen[1:] == [{"format": "markdown", "country": "TH", "task_id": "tk"}] * 2, seen)
check("core: a narrow extract(urls, format) still works", narrow and narrow[0]["content"] == "narrow", narrow)


async def _safe(url):
    return True


web_tools.async_is_safe_url = _safe
reset()
out = json.loads(registry.dispatch("web_extract", {"urls": ["http://open.example.org/"], "country": "nl"},
                                   task_id="task-x"))
log = requests_log()
check("core: web_extract(country=) reaches the plugin with the task's session",
      log == [f"proxy nl-session-{le.residential_session('task-x', 'NL')} open.example.org/"]
      and "exit NL" in out["results"][0]["content"], (log, out))
out = json.loads(registry.dispatch("web_extract", {"urls": ["http://blocked.co.th/z"]}, task_id="task-y"))
check("core: web_extract without country: automatic retry",
      "fetched through the residential proxy, exit TH" in out["results"][0]["content"], out)
out = registry.dispatch("web_extract", {"urls": ["http://open.example.org/"], "country": "xyz"})
check("core: malformed country refused", "two-letter" in out, out)
out = registry.dispatch("web_extract", {"urls": ["http://open.example.org/"], "country": "ÄÖ"})
check("core: non-ASCII letters refused by core", "ISO country code" in out, out)
env(proxy=False)
out = registry.dispatch("web_extract", {"urls": ["http://open.example.org/"], "country": "NL"})
check("core: country refused for a backend without the capability", "not supported" in out, out)
env(proxy=True)

stub = generate_hermes_tools_module(["web_extract"])
check("hermes_tools stub: country parameter sent",
      "def web_extract(urls: list, char_limit: int = None, country: str = None):" in stub
      and '"country": country' in stub, stub[-600:])
doc = dict(_TOOL_DOC_LINES)["web_extract"]
check("execute_code doc line names country", "country: str = None" in doc, doc)

print("FAILED: " + ", ".join(failures) if failures else "all passed")
sys.exit(1 if failures else 0)
