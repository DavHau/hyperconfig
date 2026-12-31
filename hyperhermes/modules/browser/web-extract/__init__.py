"""web_extract backend `local-extract`: fetch and extract on this host.

Each URL runs fetch.py in its own child process under a separate Nix
interpreter (curl_cffi, trafilatura, pymupdf, camoufox). Those libraries
stay out of the sealed hermes venv, and a hang or crash costs one page,
not the agent. The child gets no secrets: its environment is built from
scratch, with HOME and TMPDIR in its own temp dir. It runs in its own
process group, so a timeout takes its browser down, and the temp dir,
browser profile included, goes with it.

At most MAX_WORKERS of them run at once in this process, whichever
session, subagent or cron job asked (each may start a headless Camoufox);
the others wait for a slot within their own timeout.

The host's residential proxy (RESIDENTIAL_PROXY_URL, hyperhermes'
browser.residentialProxy), when it has one, is used two ways, both inside
web_extract (and so in execute_code's hermes_tools.web_extract too):

  - automatically: a page blocked from this host's IP (fetch.py kind
    "blocked": a bot wall, challenge page, HTTP 403/451; or "dropped": the
    connection closed mid-response), or one whose site does not answer
    this host at all ("no_answer": no TCP connection or TLS handshake
    within fetch.py's CONNECT_TIMEOUT; some sites silently drop a VPN
    exit), is fetched once more through the proxy, its exit in the URL's
    country (ccTLD, else the proxy's default), in the same worker slot and
    within the same TIMEOUT. A host that answered only through the proxy
    goes there at once for SILENT_TTL. Never for search-engine result
    pages (their errors point at web_search), 404/410, DNS, private
    addresses, 429, 5xx or a site that connects and is then slow: the
    proxy does not make it faster. A site that is simply down looks like
    one that ignores us and costs one retry with next to no traffic.
    Bounded per
    agent process: AUTO_PER_HOUR retries per rolling hour, none for an
    hour after the proxy answered 402 (traffic used up), none at all with
    HERMES_RESIDENTIAL_AUTO=0 (browser.residentialProxy.autoFallback);
  - on request: web_extract's `country` (hermes core patch
    hermes-web-extract-country.patch offers it only when this provider's
    supports_extract_country() is true) fetches through the proxy, exit in
    that country, without a direct attempt and past the extract cache.

Each task gets its own sticky exit per country (a proxy session id derived
from the task id and country), so parallel subagents neither share nor
hop IPs. Every error names the next step: whether the proxy was tried,
and what is left (browser_navigate, another country, another source).
"""

from __future__ import annotations

import asyncio
import collections
import hashlib
import ipaddress
import json
import logging
import os
import re
import shutil
import signal
import tempfile
import threading
import time
from typing import Any, Dict, List, Optional, Tuple
from urllib.parse import urlsplit

from agent.web_search_provider import WebSearchProvider

from .serp import is_serp

logger = logging.getLogger(__name__)

PYTHON = "@python@"
SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fetch.py")
# Hard stop for one URL, both attempts and the wait for a worker included;
# under hermes' 120s cap for the whole web_extract call.
TIMEOUT = 110
# fetch.py's own budget for one run (its BUDGET); the plugin kills the
# worker a little after it (WORKER_GRACE).
FETCH_BUDGET = 100
WORKER_GRACE = 8
# When an automatic retry through the proxy is possible, the direct run
# leaves this much of TIMEOUT for it; the retry is skipped (and the error
# says so) with less than AUTO_MIN_LEFT left.
AUTO_RESERVE = 40
AUTO_MIN_LEFT = 20
# Concurrent fetch.py workers per process (all sessions, subagents, cron).
MAX_WORKERS = int(os.environ.get("HERMES_WEB_EXTRACT_MAX_WORKERS", "6") or 6)
# A threading semaphore: tool handlers run their coroutines on different
# event loops (one per tool thread), which an asyncio one cannot span.
_WORKERS = threading.BoundedSemaphore(MAX_WORKERS)

# Automatic residential retries per agent process and rolling hour.
AUTO_PER_HOUR = int(os.environ.get("HERMES_RESIDENTIAL_AUTO_PER_HOUR", "60") or 60)
EXHAUSTED_LATCH = 3600  # seconds without the proxy after a 402
_auto_lock = threading.Lock()
_auto_times: collections.deque = collections.deque()
_exhausted_until = 0.0
# Hosts that did not answer this host directly but did through the proxy
# (host -> until when), so their next URL does not wait for the direct
# attempt again. Not prolonged by use: after SILENT_TTL the direct way is
# tried once more. Past SILENT_MAX hosts the oldest entry goes.
SILENT_TTL = 3600
SILENT_MAX = 256
_silent: Dict[str, float] = {}
# Per-process fallback session when no task id reaches the provider.
_PROCESS_TASK = f"pid{os.getpid()}"

BROWSER_NEXT = "browser_navigate (it clears JS challenges and can solve captchas)"
EXHAUSTED_TEXT = ("The residential proxy's paid traffic is used up (it answered 402 within the last hour); "
                  "do not retry through it; go on without it and tell the user.")


async def _worker_slot(deadline: float) -> bool:
    while not _WORKERS.acquire(blocking=False):
        if time.monotonic() >= deadline:
            return False
        await asyncio.sleep(0.2)
    return True


def residential_session(task_id: Optional[str], country: str) -> str:
    """The proxy's sticky session id of this task and country (6-10 alphanumerics)."""
    return hashlib.sha256(f"{task_id or 'default'}:{country.lower()}".encode()).hexdigest()[:10]


def _residential_available() -> bool:
    return bool(re.fullmatch(r"http://127\.0\.0\.1:[0-9]+", os.environ.get("RESIDENTIAL_PROXY_URL", "")))


def _auto_enabled() -> bool:
    return os.environ.get("HERMES_RESIDENTIAL_AUTO", "1").strip().lower() not in ("0", "false", "no", "off")


def _default_country() -> str:
    c = os.environ.get("RESIDENTIAL_PROXY_COUNTRY", "") or "SG"
    return c.upper() if re.fullmatch(r"[A-Za-z]{2}", c) else "SG"


# ccTLDs that sites use as generic names, not as a country.
GENERIC_TLDS = frozenset("io co ai me tv cc ly fm gg to sh so ws eu su ac".split())
TLD_COUNTRY = {"uk": "GB"}


def auto_country(url: str) -> str:
    """The exit country for a blocked URL: its ccTLD (shop.co.th -> TH,
    x.com.tw -> TW, x.co.uk -> GB) unless that is used generically (.io,
    .co, .ai, ...), else the proxy's default."""
    host = (urlsplit(url).hostname or "").rstrip(".").lower()
    try:
        ipaddress.ip_address(host)
        return _default_country()
    except ValueError:
        pass
    tld = host.rsplit(".", 1)[-1]
    if len(tld) == 2 and tld.isalpha() and tld not in GENERIC_TLDS:
        return TLD_COUNTRY.get(tld, tld.upper())
    return _default_country()


def serp_text(url: str) -> str:
    host = urlsplit(url).hostname or url
    return (f"Search engines rate-limit and wall page fetches of their result pages ({host}). "
            "Use web_search (limit up to 20) instead; do not retry this URL, and do not fetch result "
            "pages through the browser or the residential proxy.")


def _is_block(result: Dict[str, Any]) -> bool:
    # The kind alone: fetch.py maps a site's 403/451 to "blocked", while a
    # 403 of the residential proxy itself is "proxy_error".
    return result.get("kind") in ("blocked", "dropped")


def _latched() -> bool:
    return time.monotonic() < _exhausted_until


def _latch_exhausted() -> None:
    global _exhausted_until
    with _auto_lock:
        _exhausted_until = time.monotonic() + EXHAUSTED_LATCH
    logger.warning("local-extract: residential proxy answered 402 (traffic used up); "
                   "no automatic retries through it for %ds", EXHAUSTED_LATCH)


def _take_auto_slot() -> bool:
    """Count one automatic retry against the hourly cap; False when it is used up."""
    now = time.monotonic()
    with _auto_lock:
        while _auto_times and now - _auto_times[0] >= 3600:
            _auto_times.popleft()
        if len(_auto_times) >= AUTO_PER_HOUR:
            return False
        _auto_times.append(now)
        return True


def _host(url: str) -> str:
    return (urlsplit(url).hostname or "").rstrip(".").lower()


def _known_silent(host: str) -> bool:
    with _auto_lock:
        if _silent.get(host, 0.0) > time.monotonic():
            return True
        _silent.pop(host, None)
        return False


def _remember_silent(host: str) -> None:
    with _auto_lock:
        _silent.pop(host, None)
        while len(_silent) >= SILENT_MAX:
            del _silent[next(iter(_silent))]
        _silent[host] = time.monotonic() + SILENT_TTL


def _forget_silent(host: str) -> None:
    with _auto_lock:
        _silent.pop(host, None)


def _curl_hint(cc: str) -> str:
    """What to do in the terminal about a site that does not answer this host."""
    return ("In the terminal use curl --connect-timeout 10 and no --retry after a connect timeout; a small file comes "
            f'through the proxy with -x "$RESIDENTIAL_PROXY_URL" -U {cc.lower()}: (paid, no large files).')


def _failed(url: str, error: str) -> Dict[str, Any]:
    return {"url": url, "title": "", "content": "", "error": error}


def _ok(url: str, result: Dict[str, Any], note: str = "") -> Dict[str, Any]:
    title = result.get("title", "")
    content = f"{note}\n\n{result['content']}" if note else result["content"]
    return {
        "url": url, "title": title, "content": content, "raw_content": content,
        "metadata": {"sourceURL": url, "title": title},
    }


def _reason(result: Dict[str, Any]) -> str:
    return (result.get("reason") or result.get("error") or "").rstrip(".")


async def _stop(proc: asyncio.subprocess.Process) -> None:
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    await proc.wait()


async def _extract_one(url: str, fmt: str, country: Optional[str] = None,
                       task_id: Optional[str] = None) -> Dict[str, Any]:
    deadline = time.monotonic() + TIMEOUT
    if not await _worker_slot(deadline):
        return _failed(url, (f"Extraction did not start within {TIMEOUT}s: {MAX_WORKERS} extractions already run in "
                             "this agent (all sessions and subagents). Send fewer URLs per call or wait for the "
                             "others; do not resend all of them at once."))
    try:
        if country:
            return await _extract_through_proxy(url, fmt, country.upper(), task_id, deadline)
        return await _extract_direct(url, fmt, task_id, deadline)
    finally:
        _WORKERS.release()


async def _extract_through_proxy(url: str, fmt: str, cc: str, task_id: Optional[str],
                                 deadline: float) -> Dict[str, Any]:
    """web_extract(country=...): through the proxy only, on the caller's request."""
    if not _residential_available():
        return _failed(url, "This host has no residential proxy, so `country` cannot be used; call web_extract without it.")
    if is_serp(url):
        return _failed(url, serp_text(url))
    if _latched():
        return _failed(url, EXHAUSTED_TEXT)
    result = await _extract_in_worker(url, fmt, deadline, cc, residential_session(task_id or _PROCESS_TASK, cc))
    _log_proxied(url, cc, result, "requested")
    if not result.get("error"):
        return _ok(url, result, f"(Fetched through the residential proxy, exit {cc}.)")
    if result.get("kind") == "proxy_exhausted":
        _latch_exhausted()
        return _failed(url, result["error"])
    if result.get("kind") == "serp":
        return _failed(url, serp_text(result.get("at") or url))
    if _is_block(result):
        return _failed(url, (f"{_reason(result)}, through the residential proxy ({cc}). Next: {BROWSER_NEXT}, "
                             "another country, or another source."))
    return _failed(url, result["error"])


async def _extract_direct(url: str, fmt: str, task_id: Optional[str], deadline: float) -> Dict[str, Any]:
    proxy = _residential_available()
    auto = proxy and _auto_enabled()
    host = _host(url)
    proxy_failed = None  # why, when this call already tried the proxy for a remembered host
    if (auto and _known_silent(host) and not is_serp(url) and not _latched()
            and deadline - time.monotonic() >= AUTO_MIN_LEFT and _take_auto_slot()):
        answer, proxy_failed = await _extract_silent(
            url, fmt, host, auto_country(url), f"{host} did not answer this host directly within the last hour",
            task_id, deadline, remember=False)
        if answer:
            return answer
    left = deadline - time.monotonic()
    # Leave room for the automatic retry when one could follow.
    budget = left - AUTO_RESERVE if auto and left - AUTO_RESERVE >= AUTO_MIN_LEFT else left - WORKER_GRACE
    result = await _extract_in_worker(url, fmt, deadline, budget=budget)
    if not result.get("error"):
        return _ok(url, result)
    silent = result.get("kind") == "no_answer"
    at = result.get("at") or url  # where redirects led
    serp = is_serp(url) or is_serp(at)
    if serp and (silent or _is_block(result) or result.get("kind") in ("rate_limited", "js_required")):
        return _failed(url, serp_text(at if is_serp(at) else url))
    if not (silent or _is_block(result)) or serp:
        return _failed(url, result["error"])

    reason, cc = _reason(result), auto_country(at if silent else url)
    # The browser leaves through the same address: no help when a site does not answer it.
    other = f"another source. {_curl_hint(cc)}" if silent else f"{BROWSER_NEXT}."
    retry = f'web_extract(urls, country="{cc}") (through the host\'s residential proxy, paid)'
    if not proxy:
        if silent:
            return _failed(url, (f"{reason}. Next: another source; do not resend the URL. In the terminal use "
                                 "curl --connect-timeout 10 and no --retry after a connect timeout."))
        return _failed(url, (f"{reason}. Next: {BROWSER_NEXT}; if the browser also gets a block page, "
                             "report the site as blocked, or use another source."))
    if not auto:
        return _failed(url, f"{reason}. Next: {retry}, or {other}")
    if _latched():
        return _failed(url, f"{reason}. {EXHAUSTED_TEXT} Next: " +
                       ("another source." if silent else f"{BROWSER_NEXT}, or another source."))
    if proxy_failed:
        if silent:
            return _failed(url, _both_failed(reason, cc, proxy_failed))
        return _failed(url, f"{reason}. The residential proxy ({cc}) failed just before: {proxy_failed}. Next: {BROWSER_NEXT}, "
                            "or another source.")
    left = deadline - time.monotonic()
    if left < AUTO_MIN_LEFT:
        return _failed(url, (f"{reason}. Too little of the {TIMEOUT}s was left to retry through the residential "
                             f"proxy by itself; next: {retry}, or {other}"))
    if not _take_auto_slot():
        return _failed(url, (f"{reason}. The automatic residential retries of this agent are used up for this hour "
                             f"({AUTO_PER_HOUR}); to spend more, call {retry}, or use {other}"))
    if silent:
        answer, proxy_failed = await _extract_silent(url, fmt, _host(at), cc, reason, task_id, deadline)
        return answer or _failed(url, _both_failed(reason, cc, proxy_failed))

    second = await _extract_in_worker(url, fmt, deadline, cc, residential_session(task_id or _PROCESS_TASK, cc),
                                      budget=left - WORKER_GRACE)
    _log_proxied(url, cc, second, "auto")
    if not second.get("error"):
        return _ok(url, second, f"(Blocked from this host's IP; fetched through the residential proxy, exit {cc}.)")
    if second.get("kind") == "proxy_exhausted":
        _latch_exhausted()
        return _failed(url, f"{reason}. The retry through the residential proxy failed: {second['error']} "
                            f"Next: {BROWSER_NEXT}, or another source.")
    if second.get("kind") == "serp":
        return _failed(url, serp_text(second.get("at") or url))
    if _is_block(second):
        return _failed(url, (f"{_reason(second)}, from this host's IP and through the residential proxy ({cc}). "
                             f"The site blocks more than the IP: open it with {BROWSER_NEXT}, or use another "
                             "source. Do not retry web_extract on it."))
    if second.get("kind") == "proxy_error":
        return _failed(url, (f"{reason}. The retry through the residential proxy ({cc}) failed too: "
                             f"{_reason(second)}. Next: {BROWSER_NEXT}, web_extract with another country, "
                             "or another source."))
    return _failed(url, f"{reason}. Through the residential proxy ({cc}): {second['error']}")


def _both_failed(reason: str, cc: str, proxy_failed: Optional[str]) -> str:
    return (f"{reason}. Through the residential proxy ({cc}) it failed too: {proxy_failed}. Both routes failed: do not "
            "resend the URL, not with curl, the browser or another country either; use another source.")


async def _extract_silent(url: str, fmt: str, host: str, cc: str, reason: str, task_id: Optional[str], deadline: float,
                          remember: bool = True) -> Tuple[Optional[Dict[str, Any]], Optional[str]]:
    """The one proxied run for a URL whose `host` does not answer this host
    directly; `remember` it when the direct way was just tried. Returns
    (answer, None), or (None, why) when the proxy did not reach the site."""
    result = await _extract_in_worker(url, fmt, deadline, cc, residential_session(task_id or _PROCESS_TASK, cc),
                                      budget=deadline - time.monotonic() - WORKER_GRACE)
    _log_proxied(url, cc, result, "auto")
    kind = result.get("kind")
    if kind == "private_address" or (kind == "network" and _reason(result).startswith("DNS lookup")):
        return _failed(url, result["error"]), None  # found here, before that hop went to the proxy
    if kind == "serp":
        return _failed(url, serp_text(result.get("at") or url)), None
    if kind in ("proxy_error", "no_answer", "network", "dropped"):
        _forget_silent(host)
        return None, _reason(result)
    if kind == "proxy_exhausted":
        _latch_exhausted()
        return _failed(url, f"{reason}. The retry through the residential proxy failed: {result['error']} "
                            "Next: another source."), None
    if remember and (not result.get("error") or result.get("status")):  # the site answered, be it with a 404
        _remember_silent(host)
    if not result.get("error"):
        return _ok(url, result, (f"(This site does not answer this host directly; fetched through the residential proxy, "
                                 f"exit {cc}. {_curl_hint(cc)})")), None
    if kind == "timeout":
        return _failed(url, (f"{reason}. Through the residential proxy ({cc}) the page did not arrive in time either. "
                             "Next: another source; do not resend the URL.")), None
    if kind in ("blocked", "js_required"):  # the browser has to take the proxy too
        return _failed(url, (f"{reason}. Through the residential proxy ({cc}) it answers, but: {_reason(result)}. "
                             f'Next: browser_navigate(url, country="{cc}"), or another source.')), None
    if kind in ("unsupported", "unreadable"):  # their own advice is a direct curl, which gets no answer
        return _failed(url, f"{reason}. Through the residential proxy ({cc}): {_reason(result)}. {_curl_hint(cc)}"), None
    if kind == "too_large":
        return _failed(url, (f"{reason}. Through the residential proxy ({cc}): {_reason(result)}. That proxy is paid and "
                             "not for large files, and a direct curl gets no answer: use another source, or tell the user.")), None
    return _failed(url, f"{reason}. Through the residential proxy ({cc}): {result['error']}"), None


def _log_proxied(url: str, cc: str, result: Dict[str, Any], why: str) -> None:
    # The only accounting of the proxy's traffic there is (the gateway keeps
    # none): one line per proxied run, with what fetch.py downloaded.
    logger.info("local-extract: residential %s %s %s %s bytes %s", why, urlsplit(url).hostname, cc,
                result.get("bytes", "?"), result.get("kind") or result.get("via") or "ok")


async def _extract_in_worker(url: str, fmt: str, deadline: float, country: Optional[str] = None,
                             session: Optional[str] = None, budget: Optional[float] = None) -> Dict[str, Any]:
    """One fetch.py run; its JSON (error, kind, status, reason, bytes on failure)."""
    budget = int(max(1, min(FETCH_BUDGET, budget if budget is not None else FETCH_BUDGET)))
    started = time.monotonic()
    stop_at = min(deadline, started + budget + WORKER_GRACE)
    tmp = tempfile.mkdtemp(prefix="local-extract-")
    try:
        env = {"HOME": tmp, "LANG": "C.UTF-8", "PATH": "/nonexistent", "TMPDIR": tmp,
               # Nothing importable from where the gateway stands (cwd below): the agent's workspace, which its
               # sandboxed shell can write.
               "PYTHONSAFEPATH": "1",
               "LOCAL_EXTRACT_BUDGET": str(budget)}
        args = [url, fmt]
        if country:
            # Only the proxy's address: it holds no secret (the proxy keeps
            # the provider's credentials and gates who connects).
            env["RESIDENTIAL_PROXY_URL"] = os.environ.get("RESIDENTIAL_PROXY_URL", "")
            args.append(country)
            if session:
                args.append(session)
        proc = await asyncio.create_subprocess_exec(
            PYTHON, SCRIPT, *args,
            stdin=asyncio.subprocess.DEVNULL, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
            env=env, cwd=tmp, start_new_session=True,
        )
        try:
            out, err = await asyncio.wait_for(proc.communicate(), timeout=max(stop_at - time.monotonic(), 1))
        except asyncio.TimeoutError:
            await _stop(proc)
            return {"url": url, "kind": "timeout", "error": (
                f"Extraction did not finish within {int(stop_at - started)}s: the site is slow or stalls automated clients. "
                "Next: browser_navigate once, or another source. Do not resend the same URL.")}
        except asyncio.CancelledError:
            await _stop(proc)
            raise
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    try:
        result = json.loads(out)
    except ValueError:
        tail = err.decode("utf-8", "replace").strip().splitlines()[-1:] or [f"exit status {proc.returncode}"]
        logger.warning("local-extract: worker failed for %s: %s", url, tail[0])
        return {"url": url, "kind": "crash", "error": f"Extractor crashed: {tail[0]}"}
    if result.get("error"):
        logger.info("local-extract: %s: %s (%s)%s", url, result.get("kind"), result.get("status"),
                    f" via {country}" if country else "")
    elif result.get("via") == "browser":
        logger.info("local-extract: %s: rendered in the browser", url)
    return result


class LocalExtractProvider(WebSearchProvider):
    @property
    def name(self) -> str:
        return "local-extract"

    @property
    def display_name(self) -> str:
        return "Local extract (curl_cffi + trafilatura)"

    def is_available(self) -> bool:
        return os.access(PYTHON, os.X_OK)

    def supports_search(self) -> bool:
        return False

    def supports_extract(self) -> bool:
        return True

    def supports_extract_country(self) -> bool:
        """web_extract's `country` (hermes-web-extract-country.patch): only with a proxy on this host."""
        return _residential_available()

    async def extract(self, urls: List[str], **kwargs: Any) -> List[Dict[str, Any]]:
        fmt = "text" if kwargs.get("format") == "text" else "markdown"
        country = kwargs.get("country")
        if country is not None and not re.fullmatch(r"[A-Za-z]{2}", str(country)):
            return [_failed(u, "country must be a two-letter ISO code, e.g. TH, US, DE.") for u in urls]
        task_id = kwargs.get("task_id")
        return list(await asyncio.gather(*(_extract_one(u, fmt, country, task_id) for u in urls)))


def register(ctx) -> None:
    ctx.register_web_search_provider(LocalExtractProvider())
