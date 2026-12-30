"""Fetch one URL and print its readable content as one JSON object.

Usage: fetch.py URL [markdown|text] [COUNTRY [SESSION]]

With COUNTRY (two letters) and RESIDENTIAL_PROXY_URL in the environment,
every connection, the browser retry's included, goes through the host's
residential proxy, its exit in that country (the proxy username, with
SESSION for a sticky exit; the proxy holds the provider's credentials).
The plugin (./__init__.py) passes both for web_extract's `country` and
for its automatic retry of a page blocked from this host's IP or of a
site that does not answer this host. Search-result pages are refused then,
behind a redirect too (./serp.py). Through
the proxy (paid traffic) the plain fetch's response is capped at
RESIDENTIAL_MAX_BYTES, and the browser retry loads no images, media or
fonts and stops once the run has received RESIDENTIAL_RENDER_MAX_BYTES
(its downloads are cut and new connections refused).
LOCAL_EXTRACT_BUDGET (seconds, default BUDGET) is the time this run may
take: the plugin shortens it so a proxied retry still fits its timeout.

Output: {"url", "title", "content"} or
{"url", "error", "kind", "status", "reason"}: `reason` is the error
without its advice, for the plugin to name the next step itself; "at" is
the URL that failed, after redirects.
The fetch impersonates Chrome's TLS/HTTP2 fingerprint (curl_cffi);
trafilatura keeps the main content of HTML, pymupdf reads PDFs. A page
that comes back blocked or JavaScript-only is loaded once more in a
headless Camoucat (anti-detect Firefox) behind a guard proxy, and the
rendered DOM goes through the same extraction. Errors say why a page
failed (blocked, rate limited, needs JavaScript, missing, network), so
the agent can pick the next step instead of retrying.
"""

import asyncio
import base64
import importlib.util
import ipaddress
import json
import os
import re
import random
import socket
import sys
import threading
import time
from urllib.parse import urljoin, urlsplit, urlunsplit

from curl_cffi import CurlOpt, requests
from curl_cffi.requests.exceptions import RequestException

# By path: the script's directory is not on sys.path (PYTHONSAFEPATH).
_spec = importlib.util.spec_from_file_location("serp", os.path.join(os.path.dirname(os.path.abspath(__file__)), "serp.py"))
_serp = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(_serp)
is_serp = _serp.is_serp

IMPERSONATE = "chrome"
TIMEOUT = 30  # seconds per request
# The part of TIMEOUT that connecting (TCP and TLS) may take. A site that
# answers does so in well under a second; 10 s leaves room for several
# resends of a lost packet on a bad line. Past it the site does not answer
# this host at all (kind "no_answer"), which the plugin may retry through
# the residential proxy. Through that proxy connecting includes the way to
# an exit (whole pages took 2.4 to 4.8 s), hence more; http is tunnelled
# there like https, so that this counts as connecting too. Both together
# stay under 30 s for a site that is down.
CONNECT_TIMEOUT = 10
RESIDENTIAL_CONNECT_TIMEOUT = 15
MAX_REDIRECTS = 8
MAX_BYTES = 25 * 1024 * 1024
# Through the residential proxy every byte is paid.
RESIDENTIAL_MAX_BYTES = 5 * 1024 * 1024
# The browser retry through the proxy: all of the run's traffic (the plain
# fetch's included). Larger than the page cap, as a JavaScript app's
# scripts alone can pass 5 MB; images, media and fonts are not loaded.
RESIDENTIAL_RENDER_MAX_BYTES = 10 * 1024 * 1024
# Below this much extracted text a page is a shell: a challenge
# interstitial or a JavaScript app.
THIN_TEXT = 300

CAMOUCAT = "@camoucat@"

# The residential exit of this run (main), or None for the direct one.
RESIDENTIAL = None  # (proxy host, port, proxy username)
# Bytes received from sites in this run (bodies of the plain fetch, all
# of the browser's traffic), reported as "bytes" for the proxy's accounting.
RECEIVED = 0
# The URL being fetched, after redirects ("at" of a failure).
CURRENT = None


def residential_from(country, session=None):
    """(proxy host, port, proxy username): the username is the country, or
    `<cc>-session-<id>` for a sticky exit (the caller's task keeps its IP)."""
    url = os.environ.get("RESIDENTIAL_PROXY_URL", "")
    m = re.fullmatch(r"http://(127\.0\.0\.1):([0-9]+)", url)
    if not m or not re.fullmatch(r"[A-Za-z]{2}", country or ""):
        raise Failure("invalid_request", "No residential proxy on this host, or not a two-letter country code.")
    if session is not None and not re.fullmatch(r"[A-Za-z0-9]{6,10}", session):
        raise Failure("invalid_request", "Bad residential session id.")
    user = country.lower() + (f"-session-{session}" if session else "")
    return m.group(1), int(m.group(2)), user


def residential_auth():
    return "Basic " + base64.b64encode(f"{RESIDENTIAL[2]}:x".encode()).decode()


def proxy_failure(status, reason):
    """The residential proxy's own refusal (its 402/502/4xx) as a Failure."""
    if status == 402:
        return Failure("proxy_exhausted", "The residential proxy refused: its paid traffic is used up (or the account was suspended)", status,
                       "Do not retry through it; go on without it and tell the user.")
    detail = " ".join(str(x) for x in (status or "", reason) if x)
    return Failure("proxy_error", "The residential proxy could not reach the site" + (f" ({detail})" if detail else ""), status,
                   "Try another country, later, or without it.")


# Firefox's own errors when the residential proxy refuses a tunnel.
NS_PROXY_ERROR = re.compile(r"NS_ERROR_PROXY_[A-Z_]+|NS_ERROR_UNKNOWN_PROXY_HOST")
# Plain-fetch failures that a real browser may get past.
RENDER_ON = ("blocked", "js_required")
# Seconds. The whole URL stays inside BUDGET (the plugin kills the
# worker a little later); the browser gets at most RENDER_MAX of it, and
# is not tried with less than RENDER_MIN left. A challenge interstitial
# gets up to CHALLENGE_WAIT to reload into the page (its Turnstile box,
# if it draws one, is ticked).
BUDGET = 100  # LOCAL_EXTRACT_BUDGET overrides it (main)
RENDER_MAX = 75
RENDER_MIN = 20
CHALLENGE_WAIT = 30
NETWORKIDLE = 10
SETTLE = 6

# Markers of an anti-bot interstitial, matched in the lowercased head of
# the body. Normal pages carry some vendor scripts too (Cloudflare injects
# /cdn-cgi/challenge-platform everywhere), so these only count on an
# error status or a page with almost no text.
CHALLENGE_MARKERS = {
    "Cloudflare": (
        "<title>just a moment...</title>",
        "cf-browser-verification",
        "cf_chl_opt",
        "attention required! | cloudflare",
        "enable javascript and cookies to continue",
    ),
    "DataDome": ("captcha-delivery.com", "geo.captcha-delivery"),
    "PerimeterX": ("px-captcha", "_pxappid"),
    "Imperva": ("_incapsula_resource", "incapsula incident"),
    "Akamai": ("access denied</title>", "errors.edgesuite.net"),
    "AWS WAF": ("awswaf", "aws-waf-token"),
    "Sucuri": ("sucuri website firewall",),
    "CAPTCHA": ("g-recaptcha", "h-captcha", "hcaptcha.com", "cf-turnstile", "captcha challenge"),
}
JS_MARKERS = (
    "enable javascript",
    "requires javascript",
    "javascript is required",
    "javascript is disabled",
    "you need to enable javascript",
    "verify your browser",
)


class Failure(Exception):
    """kind: machine-readable class; reason: what happened (no trailing
    period); advice: the next step, appended to the message."""

    def __init__(self, kind, reason, status=None, advice=""):
        reason = reason.rstrip(".")
        super().__init__(f"{reason}. {advice}" if advice else f"{reason}.")
        self.kind = kind
        self.status = status
        self.reason = reason
        self.advice = advice


# The next step after a block, for the default texts (the plugin replaces
# them with its own once it knows whether the proxy was tried).
BLOCK_NEXT = "Next: browser_navigate (it clears JS challenges and can solve captchas), or another source."


def vendor_of(headers, head):
    """Anti-bot vendor named by the response headers or body markers, or None."""
    server = headers.get("server", "").lower()
    if "cf-ray" in headers or server == "cloudflare":
        hint = "Cloudflare"
    elif "x-datadome" in headers or "datadome" in headers.get("set-cookie", "").lower():
        hint = "DataDome"
    elif "akamaighost" in server:
        hint = "Akamai"
    elif "x-amzn-waf-action" in headers or "x-amz-cf-id" in headers:
        hint = "AWS CloudFront/WAF"
    else:
        hint = None
    for vendor, markers in CHALLENGE_MARKERS.items():
        if any(m in head for m in markers):
            return vendor if vendor != "CAPTCHA" or hint is None else f"{hint} CAPTCHA"
    return hint


def over_render_cap():
    """True once a run through the residential proxy received more than
    RESIDENTIAL_RENDER_MAX_BYTES (paid traffic)."""
    return bool(RESIDENTIAL) and RECEIVED > RESIDENTIAL_RENDER_MAX_BYTES


def render_cap_failure():
    return Failure("too_large", f"The page pulled over {RESIDENTIAL_RENDER_MAX_BYTES // 1048576} MB through the residential "
                   "proxy in the headless browser (paid traffic), so the load was stopped", None,
                   "Next: browser_navigate, or another source.")


def challenge_in(head):
    return any(m in head for markers in CHALLENGE_MARKERS.values() for m in markers)


def public_addr(host, port):
    """The address to dial for host, refusing hosts that resolve to private,
    loopback or link-local addresses."""
    try:
        infos = socket.getaddrinfo(host, port, type=socket.SOCK_STREAM)
    except socket.gaierror:
        raise Failure("network", f"DNS lookup failed for {host}: the host does not exist or DNS is down", None, "Check the URL; do not guess hostnames.")
    for info in infos:
        addr = ipaddress.ip_address(info[4][0].split("%", 1)[0])
        if not addr.is_global:
            raise Failure("private_address", f"Blocked: {host} resolves to a private or internal address ({addr}).")
    return infos[0][4][0]


def check_public(url):
    parts = urlsplit(url)
    if parts.scheme not in ("http", "https") or not parts.hostname:
        raise Failure("invalid_url", f"Not an http(s) URL: {url}")
    public_addr(parts.hostname, parts.port or (443 if parts.scheme == "https" else 80))


def network_failure(url, exc):
    host = urlsplit(url).hostname
    text = str(exc)
    code = getattr(exc, "code", None)
    code = int(code) if code is not None else None
    # libcurl error codes (CURLcode). A timeout while connecting reads
    # "Connection timed out" or "SSL connection timeout"; one after that
    # "Operation too slow" or "Operation timed out" (the site is slow).
    if code == 28 and "resolving timed out" in text.lower():
        return Failure("network", f"DNS lookup timed out for {host}", None, "Try again later.")
    if code == 28 and re.search(r"connection time(d )?out|failed to connect|CONNECT aborted", text, re.I):
        limit = RESIDENTIAL_CONNECT_TIMEOUT if RESIDENTIAL else CONNECT_TIMEOUT
        return Failure("no_answer", f"{host} did not answer within {limit}s (no TCP connection or no TLS handshake): "
                       "it is down or ignores this address", None, "Use another source; do not resend the same URL.")
    if code == 28 or "timed out" in text.lower():
        return Failure("timeout", f"Timed out after {TIMEOUT}s fetching {host}: the site is slow or stalls automated clients", None,
                       "Next: browser_navigate once, or another source; do not resend the same URL.")
    if code in (6, 5):
        return Failure("network", f"DNS lookup failed for {host}: the host does not exist or DNS is down", None,
                       "Check the URL; do not guess hostnames.")
    if code == 7:
        return Failure("network", f"Could not connect to {host} (refused or unreachable)")
    if code in (35, 51, 53, 54, 58, 59, 60, 77, 80, 83, 90, 91):
        return Failure("network", f"TLS error talking to {host}: {text}")
    if code in (52, 55, 56, 92):
        return Failure("dropped", f"{host} closed the connection mid-response (some sites do this to automated clients)", None,
                       BLOCK_NEXT)
    return Failure("network", f"Network error fetching {host}: {text}")


def serp_failure(url):
    global CURRENT
    CURRENT = url
    return Failure("serp", f"{urlsplit(url).hostname} is a search engine's result page, which is not fetched through the "
                   "residential proxy", None, "Use web_search.")


def fetch(url):
    """GET with Chrome impersonation, redirects checked hop by hop. Returns
    (final_url, status, headers, body)."""
    global CURRENT, RECEIVED
    proxy, options = {}, {}
    if RESIDENTIAL:
        # The proxy dials the site; the private-address check still runs on
        # the name here, so a URL naming an internal host is refused first.
        proxy = {"proxy": f"http://{RESIDENTIAL[0]}:{RESIDENTIAL[1]}",
                 "proxy_auth": (RESIDENTIAL[2], "x")}
        options = {"curl_options": {CurlOpt.HTTPPROXYTUNNEL: 1}}
    # curl_cffi: (limit to connect, rest); their sum is the longest silence afterwards.
    connect = RESIDENTIAL_CONNECT_TIMEOUT if RESIDENTIAL else CONNECT_TIMEOUT
    timeout = (connect, TIMEOUT - connect)
    with requests.Session(impersonate=IMPERSONATE, **options) as session:
        for _ in range(MAX_REDIRECTS + 1):
            CURRENT = url
            check_public(url)
            if RESIDENTIAL and is_serp(url):
                raise serp_failure(url)
            try:
                response = session.get(url, allow_redirects=False, timeout=timeout, stream=True, **proxy)
            except RequestException as exc:
                if RESIDENTIAL:
                    m = re.search(r"CONNECT tunnel failed, response (\d+)", str(exc))
                    if m:
                        refusal = getattr(exc.response, "headers", None) or {}
                        raise proxy_failure(int(m.group(1)), refusal.get("x-residential-proxy-error", ""))
                raise network_failure(url, exc)
            try:
                headers = {k.lower(): v for k, v in response.headers.items()}
                status = response.status_code
                location = headers.get("location")
                if status in (301, 302, 303, 307, 308) and location:
                    url = urljoin(url, location)
                    continue
                declared = headers.get("content-length", "")
                if declared.isdigit() and int(declared) > MAX_BYTES:
                    raise Failure("too_large", f"Response is {int(declared) // 1048576} MB, over the {MAX_BYTES // 1048576} MB limit", status, "Download it with the terminal (curl -o) instead.")
                chunks, size = [], 0
                try:
                    for chunk in response.iter_content():
                        size += len(chunk)
                        RECEIVED += len(chunk)
                        if size > MAX_BYTES:
                            raise Failure("too_large", f"Response exceeds the {MAX_BYTES // 1048576} MB limit", status, "Download it with the terminal (curl -o) instead.")
                        chunks.append(chunk)
                except RequestException as exc:
                    raise network_failure(url, exc)
                return url, status, headers, b"".join(chunks)
            finally:
                response.close()
    raise Failure("redirect_loop", f"More than {MAX_REDIRECTS} redirects; last target {url}.")


def status_failure(status, headers, head):
    vendor = vendor_of(headers, head)
    if status == 429:
        retry = headers.get("retry-after")
        wait = f", Retry-After {retry}" if retry else ""
        return Failure("rate_limited", f"Rate limited by the site (HTTP 429{wait})", status,
                       "Wait before hitting this host again, or use another source.")
    if status in (404, 410):
        return Failure("not_found", f"Not found (HTTP {status})", status,
                       "The URL is probably wrong; search for the right page instead of guessing paths.")
    if status == 401:
        return Failure("auth_required", "Login required (HTTP 401)", status)
    # A bare 503 behind a CDN (Cloudflare and CloudFront tag every response)
    # is the origin being down, not a block: for 503 only body markers count.
    if challenge_in(head) or (status == 403 and vendor):
        kind = "JS challenge" if any(m in head for m in JS_MARKERS) or "just a moment" in head else "block page"
        return Failure("blocked", f"Blocked by {vendor or 'the site'}'s bot protection (HTTP {status}, {kind})", status, BLOCK_NEXT)
    if status == 403:
        return Failure("blocked", "Forbidden (HTTP 403): the site refuses automated clients or this IP", status, BLOCK_NEXT)
    if status == 451:
        return Failure("blocked", "Unavailable for legal reasons (HTTP 451): the site refuses visitors from this IP's region", status, BLOCK_NEXT)
    if status >= 500:
        return Failure("http_error", f"The site failed (HTTP {status})", status, "Try again later.")
    return Failure("http_error", f"HTTP {status} from the site", status)


def decode(body, headers):
    ctype = headers.get("content-type", "")
    charset = None
    for param in ctype.split(";")[1:]:
        key, _, value = param.strip().partition("=")
        if key.lower() == "charset":
            charset = value.strip("\"' ")
    try:
        return body.decode(charset or "utf-8", errors="replace")
    except LookupError:
        return body.decode("utf-8", errors="replace")


def extract_pdf(body, url):
    import pymupdf

    try:
        doc = pymupdf.open(stream=body, filetype="pdf")
    except Exception as exc:
        raise Failure("unreadable", f"Not a readable PDF: {exc}")
    with doc:
        if doc.needs_pass:
            raise Failure("unreadable", "The PDF is password-protected.")
        pages = [page.get_text().strip() for page in doc]
        title = (doc.metadata or {}).get("title") or ""
    text = "\n\n".join(p for p in pages if p)
    if not text:
        raise Failure("unreadable", f"The PDF has {len(pages)} pages but no text layer (scanned images)", None,
                      f"Download it with the terminal (curl -fL -o <file>.pdf {url}) and read it with read_file, which OCRs scanned PDFs; for selected pages use the ocr skill.")
    return title.strip() or urlsplit(url).path.rsplit("/", 1)[-1], text


def extract_html(body, url, fmt, status, headers):
    import trafilatura

    head = body[:200_000].decode("utf-8", errors="replace").lower()
    meta = trafilatura.extract_metadata(body, default_url=url)
    title = (meta.title if meta else None) or ""
    content = trafilatura.extract(
        body,
        url=url,
        output_format="markdown" if fmt == "markdown" else "txt",
        with_metadata=fmt == "markdown",
        include_links=fmt == "markdown",
        include_tables=True,
        include_comments=False,
        favor_recall=True,
    ) or ""
    if len(content) < THIN_TEXT:
        if challenge_in(head):
            raise status_failure(status, headers, head)
        if any(m in head for m in JS_MARKERS) or (not content and "<script" in head):
            raise Failure("js_required", "The page builds its content with JavaScript; the HTML holds nothing to extract", status,
                          "Use browser_navigate.")
        content = content or (trafilatura.html2txt(body) or "").strip()
    if not content:
        raise Failure("empty", "The page has no extractable text.", status)
    return title, content


TEXT_TYPES = ("application/json", "application/xml", "application/rss+xml", "application/atom+xml",
              "application/javascript", "application/x-yaml", "application/ld+json")


def plain(url, fmt):
    final_url, status, headers, body = fetch(url)
    head = body[:200_000].decode("utf-8", errors="replace").lower()
    if status >= 400:
        raise status_failure(status, headers, head)
    ctype = headers.get("content-type", "").split(";", 1)[0].strip().lower()
    if ctype == "application/pdf" or body[:5] == b"%PDF-":
        title, content = extract_pdf(body, final_url)
    elif ctype in ("text/html", "application/xhtml+xml") or (not ctype and "<html" in head):
        title, content = extract_html(body, final_url, fmt, status, headers)
    elif ctype.startswith("text/") or ctype in TEXT_TYPES or ctype.endswith("+json") or ctype.endswith("+xml"):
        title, content = "", decode(body, headers)
    else:
        raise Failure("unsupported", f"Unsupported content type {ctype or 'unknown'}", status,
                      "Download it with the terminal (curl -o) and process it there.")
    return final_url, title, content


def read_page(page):
    from playwright.sync_api import Error as PlaywrightError

    for _ in range(2):
        try:
            return page.content()
        except PlaywrightError:  # the page navigated while being read
            time.sleep(2)
    return ""


class GuardProxy:
    """HTTP proxy on loopback that every connection of the browser goes
    through: navigations and their redirect hops, frames, workers,
    fetches, WebSockets (Playwright's routing in Firefox sees neither
    redirect hops nor WebSockets). It resolves each host itself, refuses
    non-public ones and dials the address it checked, so a second DNS
    answer cannot swap it. Refusals are kept per host."""

    def __init__(self):
        self.refused = {}
        self.loop = asyncio.new_event_loop()
        server = self.loop.run_until_complete(asyncio.start_server(self.handle, "127.0.0.1", 0))
        self.server = f"http://127.0.0.1:{server.sockets[0].getsockname()[1]}"
        threading.Thread(target=self.loop.run_forever, daemon=True).start()

    async def handle(self, reader, writer):
        try:
            head = await reader.readuntil(b"\r\n\r\n")
            request_line, _, headers = head.partition(b"\r\n")
            method, target, version = request_line.decode("latin-1").split(" ", 2)
            # CONNECT names host:port; plain HTTP comes as an absolute URI.
            parts = urlsplit(("//" if method == "CONNECT" else "") + target)
            if not parts.hostname or (method != "CONNECT" and parts.scheme != "http"):
                raise ValueError(target)
            host, port = parts.hostname, parts.port or 80
        except (ValueError, asyncio.IncompleteReadError, asyncio.LimitOverrunError):
            writer.close()
            return
        if over_render_cap():
            # paid traffic past the cap: the browser gets nothing more
            writer.write(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            writer.close()
            return
        try:
            addr = await self.loop.run_in_executor(None, public_addr, host, port)
            if RESIDENTIAL:
                # A tunnel names only the host: refused here when all of it is
                # a search engine. Others (www.google.com serves reCAPTCHA
                # too) are left to render()'s look at the main frame.
                asked = f"https://{host}/" if method == "CONNECT" else target
                if is_serp(asked):
                    raise serp_failure(asked)
                upstream_reader, upstream = await self.residential_connect(host, port)
            else:
                upstream_reader, upstream = await asyncio.open_connection(addr, port)
        except (Failure, OSError) as exc:
            if isinstance(exc, Failure):
                self.refused.setdefault(host, exc)
            status = b"403 Forbidden" if isinstance(exc, Failure) else b"502 Bad Gateway"
            writer.write(b"HTTP/1.1 " + status + b"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            writer.close()
            return
        if method == "CONNECT":
            writer.write(b"HTTP/1.1 200 Connection established\r\n\r\n")
        else:
            # One request per connection, so a reused client connection
            # never carries a request for another host to this one.
            kept = [h for h in headers.split(b"\r\n") if h and h.split(b":", 1)[0].strip().lower()
                    not in (b"connection", b"proxy-connection", b"keep-alive")]
            path = urlunsplit(("", "", parts.path or "/", parts.query, ""))
            upstream.write(b"\r\n".join([f"{method} {path} {version}".encode("latin-1"), *kept,
                                         b"Connection: close", b"", b""]))
        await asyncio.gather(pipe(reader, upstream), pipe(upstream_reader, writer, count=True))


    async def residential_connect(self, host, port):
        """A CONNECT tunnel to host:port through the residential proxy. The
        host was checked public above; the proxy resolves it again on its
        side, outside this host, so a second answer reaches nothing here."""
        reader, writer = await asyncio.open_connection(RESIDENTIAL[0], RESIDENTIAL[1])
        writer.write((f"CONNECT {host}:{port} HTTP/1.1\r\nHost: {host}:{port}\r\n"
                      f"Proxy-Authorization: {residential_auth()}\r\n\r\n").encode("latin-1"))
        await writer.drain()
        head = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), 60)
        parts = head.split(b"\r\n", 1)[0].decode("latin-1").split(" ", 2)
        status = int(parts[1]) if len(parts) > 1 and parts[1].isdigit() else 0
        if status != 200:
            writer.close()
            failure = proxy_failure(status, parts[2] if len(parts) > 2 else "")
            self.refused.setdefault(host, failure)
            raise failure
        return reader, writer



async def pipe(source, sink, count=False):
    global RECEIVED
    try:
        while data := await source.read(65536):
            if count:
                RECEIVED += len(data)
                if over_render_cap():
                    break  # paid traffic: cut the browser's downloads
            sink.write(data)
            await sink.drain()
    except OSError:
        pass
    finally:
        sink.close()


# Cloudflare's managed challenge can ask for a click on its Turnstile box. It
# sits in a cross-origin frame attached inside a closed shadow root, out of
# reach of selectors; the frame tree still lists the frame, and its host
# element's box says where the checkbox is (16 px margin plus half the
# 24 px box from the frame's left edge, vertically centred).
TURNSTILE_HOST = "challenges.cloudflare.com"
TURNSTILE_MAX_CLICKS = 3
TURNSTILE_CLICK_GAP = 8  # seconds; the widget answers a click within a few


def turnstile_box(page):
    for frame in page.frames:
        if TURNSTILE_HOST not in (frame.url or ""):
            continue
        try:
            box = frame.frame_element().bounding_box()
        except Exception:  # noqa: BLE001 - frame detached mid-look
            continue
        if box and box["width"] >= 150 and box["height"] >= 40:
            return box
    return None


def click_turnstile(page, box):
    page.mouse.move(box["x"] + 28 + random.uniform(-5, 5),
                    box["y"] + box["height"] / 2 + random.uniform(-5, 5))  # humanize draws the path
    time.sleep(random.uniform(0.15, 0.45))
    page.mouse.down()
    time.sleep(random.uniform(0.06, 0.16))
    page.mouse.up()


def render(url, deadline):
    """Load the page in a headless Camoucat with a fresh profile (in the
    worker's temp dir, gone afterwards), every connection through a
    GuardProxy. Returns (final_url, status, html)."""
    from camoucat import DefaultAddons
    from camoucat.sync_api import NewBrowser
    from camoucat.utils import launch_options
    from playwright.sync_api import Error as PlaywrightError, sync_playwright

    def left_ms():
        return max(1, int((deadline - time.monotonic()) * 1000))

    # Draw in software, as before 0.5.12: by itself the library now picks the
    # host's GPU for a headless launch, and fails on a host with several.
    os.environ["CAMOUCAT_GPU"] = "software"
    guard, statuses, documents, serps = GuardProxy(), [], set(), []
    options = launch_options(
        executable_path=CAMOUCAT, headless=True, os="linux", locale="en-US",
        # A mouse click reaches Turnstile's cross-origin frame only with
        # Firefox's COOP handling off.
        disable_coop=True, i_know_what_im_doing=True,
        # No uBlock (the browser bundles one): sites see a stock Firefox.
        exclude_addons=[DefaultAddons.UBO], pin_cpu_cores=False,
        # WebRTC's UDP would reach private addresses past the proxy.
        block_webrtc=True,
        # The default (None) adds canvas/WebGL readback noise when the
        # identity's GPU differs from the host's; off. The host GPU is still
        # probed (a short extra launch on about:blank) and claimed when browserforge
        # knows it, a software renderer (llvmpipe) included.
        canvas_noise=False,
        firefox_user_prefs={
            # Firefox sends loopback past any proxy unless told otherwise.
            "network.proxy.allow_hijacking_localhost": True,
            "network.proxy.no_proxies_on": "",
            # QUIC does not go through an HTTP proxy.
            "network.http.http3.enable": False,
        },
    )
    # Playwright's own proxy option; camoucat's would also look up the exit IP.
    options["proxy"] = {"server": guard.server}
    options["timeout"] = left_ms()
    with sync_playwright() as pw:
        # humanize belongs here, not in launch_options: since 0.5.12 this
        # process draws the mouse paths, the browser none. telemetry is off
        # in our build whatever is passed (pkgs/camoufox/python.nix).
        # pin_cpu_cores again: since 0.5.13 NewBrowser pins by default, whatever
        # launch_options was told. Unpinned, a page sees the drawn identity's core
        # count (up to 0.5.12 the host's), which a page that times workers can doubt.
        browser = NewBrowser(pw, from_options=options, humanize=True, telemetry=False, pin_cpu_cores=False)
        try:
            page = browser.new_page()

            def request(req):
                if req.is_navigation_request() and req.frame == page.main_frame:
                    documents.add(urlsplit(req.url).hostname)
                    # Redirect hops come by here, not by paid() below. Such a
                    # request may be on its way already: the load is ended and
                    # its page never returned.
                    if RESIDENTIAL and is_serp(req.url):
                        serps.append(req.url)

            def response(resp):
                if resp.request.is_navigation_request() and resp.frame == page.main_frame:
                    statuses.append(resp.status)

            def refusal():
                if serps:
                    return serp_failure(serps[0])
                return next((guard.refused[h] for h in documents if h in guard.refused), None)

            page.on("request", request)
            page.on("response", response)
            if RESIDENTIAL:
                # Paid traffic: the text needs no images, media or fonts;
                # challenge scripts and styles still load.
                # A page's script may also move on to a search-result page.
                def paid(route):
                    req = route.request
                    if req.is_navigation_request() and req.frame == page.main_frame and is_serp(req.url):
                        serps.append(req.url)
                        route.abort()
                    elif req.resource_type in ("image", "media", "font"):
                        route.abort()
                    else:
                        route.continue_()

                page.route("**/*", paid)
            try:
                page.goto(url, wait_until="domcontentloaded", timeout=left_ms())
            except PlaywrightError:
                if refusal():
                    raise refusal()
                raise
            if refusal():
                raise refusal()
            # Challenge interstitials reload into the real page, or the block
            # page, by themselves, or once their Turnstile box is ticked.
            challenge_by = min(deadline, time.monotonic() + CHALLENGE_WAIT)
            html = read_page(page)
            clicks, last_click = 0, 0.0
            while not serps and challenge_in(html[:200_000].lower()) and challenge_by - time.monotonic() > 1:
                time.sleep(1)
                if clicks < TURNSTILE_MAX_CLICKS and time.monotonic() - last_click > TURNSTILE_CLICK_GAP \
                        and turnstile_box(page):
                    time.sleep(random.uniform(0.8, 2.0))  # a person reads the box first
                    box = turnstile_box(page)
                    if box:
                        click_turnstile(page, box)
                        clicks, last_click = clicks + 1, time.monotonic()
                html = read_page(page)
            # Both waits in short steps, to end at once when the page moves on
            # to a search-result page (paid traffic).
            idle_by = min(deadline, time.monotonic() + NETWORKIDLE)
            while not serps and (left := idle_by - time.monotonic()) > 0:
                try:
                    page.wait_for_load_state("networkidle", timeout=max(1, min(500, left * 1000)))
                    break
                except PlaywrightError:  # beacons keep some pages busy forever
                    time.sleep(0.05)  # (a closed page fails at once)
            settle_by = min(deadline, time.monotonic() + SETTLE)
            while not serps and (left := settle_by - time.monotonic()) > 0:
                try:
                    page.wait_for_timeout(min(500, left * 1000))  # unlike time.sleep, it lets events in
                except PlaywrightError:
                    time.sleep(0.05)
            html = read_page(page)
            if refusal():
                raise refusal()
            return page.url, statuses[-1] if statuses else 200, html
        finally:
            browser.close()


def rendered(url, fmt, deadline):
    try:
        final_url, status, html = render(url, deadline)
    except Exception:
        if over_render_cap():  # the cut connections broke the load
            raise render_cap_failure()
        raise
    if over_render_cap():
        raise render_cap_failure()
    if status >= 400:
        raise status_failure(status, {}, html[:200_000].lower())
    title, content = extract_html(html.encode("utf-8"), final_url, fmt, status, {})
    return final_url, title, content


def both_failed(first, second):
    """One Failure for a plain fetch and a browser retry that both failed:
    one sentence when they failed alike, the proxy's refusal when that
    stopped the browser, else both reasons, with the first's advice."""
    if isinstance(second, Failure):
        if second.kind in ("proxy_exhausted", "proxy_error", "serp") or (second.kind == "too_large" and RESIDENTIAL):
            return second
        if second.kind == first.kind:
            return Failure(first.kind, f"{first.reason} (plain fetch and headless browser)", first.status, first.advice)
        browser = second.reason
    else:
        text = (str(second).splitlines() or [""])[0]
        if RESIDENTIAL and NS_PROXY_ERROR.search(text):
            return proxy_failure(None, "")
        browser = f"{type(second).__name__}: {text[:300]}"
    return Failure(first.kind, f"Plain fetch: {first.reason}; headless browser: {browser}", first.status, first.advice)


def run(url, fmt):
    started = time.monotonic()
    via = "fetch"
    try:
        final_url, title, content = plain(url, fmt)
    except Failure as first:
        left = BUDGET - (time.monotonic() - started)
        if first.kind not in RENDER_ON or left < RENDER_MIN:
            raise
        try:
            final_url, title, content = rendered(url, fmt, time.monotonic() + min(left, RENDER_MAX))
            via = "browser"
        except Failure as second:
            raise both_failed(first, second)
        except Exception as exc:  # Playwright: launch, navigation, timeouts
            raise both_failed(first, exc)
    if final_url != url:
        content = f"(Redirected to {final_url})\n\n{content}"
    return {"url": url, "title": title, "content": content, "via": via}


def main():
    global RESIDENTIAL, MAX_BYTES, BUDGET
    url = sys.argv[1]
    fmt = sys.argv[2] if len(sys.argv) > 2 else "markdown"
    try:
        BUDGET = max(1, min(BUDGET, int(os.environ.get("LOCAL_EXTRACT_BUDGET") or BUDGET)))
    except ValueError:
        pass
    try:
        if len(sys.argv) > 3:
            RESIDENTIAL = residential_from(sys.argv[3], sys.argv[4] if len(sys.argv) > 4 else None)
            MAX_BYTES = RESIDENTIAL_MAX_BYTES
        result = run(url, fmt)
    except Failure as exc:
        result = {"url": url, "error": str(exc), "kind": exc.kind, "status": exc.status, "reason": exc.reason,
                  "at": CURRENT or url}
    result["bytes"] = RECEIVED
    json.dump(result, sys.stdout, ensure_ascii=False)


if __name__ == "__main__":
    main()
