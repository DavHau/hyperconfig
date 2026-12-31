"""hyperhermes' additions to the Camofox plugin: browser_downloads and browser_solve_captcha.

Both were core patches while Camofox was in core (hyperhermes
modules/core/patches/hermes-camofox-{browser-downloads,solve-captcha}.patch, hermes v0.22.5); they
moved with Camofox into this plugin. Neither is upstream (NousResearch/hermes-agent#52939 asks for
the downloads; no captcha hook exists in hermes or camofox-browser).
"""

from __future__ import annotations

import base64
import collections
import copy
import hashlib
import json
import logging
import os
import re
import tempfile
import threading
import time
from pathlib import Path
from typing import Any, Callable, Optional
from urllib.parse import urlsplit

import requests

from tools.registry import tool_error

from . import camofox_client as client
from . import camofox_vault as vault

logger = logging.getLogger(__name__)


def _fail(message: str) -> str:
    return tool_error(message, success=False)


# ---- Downloads ----
# camofox-browser saves every download a tab starts (link, form response, script) into its own
# temp dir and lists it under GET /tabs/<id>/downloads once saved; it keeps the last 20 per tab
# and deletes them when the tab or session closes. Popups (ad tabs, target=_blank forms) are
# tabs of the same userId, so listing walks every tab of this agent's userId, and only those.
# includeData inlines base64 for every record up to maxBytes, so a save asks for exactly the
# chosen record's size; the cap is camofox's own limit for files it stores
# (MAX_FETCHED_RESOURCE_BYTES).
_DOWNLOAD_MAX_BYTES = 50 * 1024 * 1024
_DOWNLOAD_WAIT_SECONDS = 15.0
_DOWNLOAD_POLL_SECONDS = 1.0


def _session_downloads(session: dict[str, Any]) -> Optional[list[dict[str, Any]]]:
    """Every download record of this task's tabs (its session key; popups carry it too), oldest
    first, each tagged with its tab; None when the task has no tab at all. Other tasks sharing the
    userId (parallel sessions on the profile's context) keep theirs."""
    tabs = client.get("/tabs", params=client.user_params(session)).get("tabs") or []
    tabs = [t for t in tabs if isinstance(t, dict) and t.get("listItemId") in (None, session.get("session_key"))]
    if not tabs:
        return None
    items: list[dict[str, Any]] = []
    for tab in tabs:
        tab_id = tab.get("tabId") if isinstance(tab, dict) else None
        if not tab_id:
            continue
        try:
            data = client.get(f"/tabs/{tab_id}/downloads", params=client.user_params(session))
        except requests.HTTPError as e:
            if e.response is not None and e.response.status_code in (404, 410):
                continue  # closed between the two calls
            raise
        for record in data.get("downloads", []):
            if isinstance(record, dict) and record.get("id"):
                items.append({**record, "_tab_id": tab_id})
    items.sort(key=lambda r: str(r.get("createdAt") or ""))
    return items


def _download_view(record: dict[str, Any]) -> dict[str, Any]:
    failure = record.get("failure")
    return {"id": record["id"], "filename": record.get("suggestedFilename"), "size": record.get("bytes"),
            "mime": record.get("mimeType"), "url": record.get("url"), "created": record.get("createdAt"),
            "status": f"failed: {failure}" if failure else "complete"}


def _wait_for_new_download(session: dict[str, Any]) -> Optional[list[dict[str, Any]]]:
    """List downloads; when none is new since this task last looked, poll briefly, since camofox
    lists a download only after it finished saving it."""
    seen = session.setdefault("seen_downloads", set())
    deadline = time.monotonic() + _DOWNLOAD_WAIT_SECONDS
    while True:
        items = _session_downloads(session)
        if items is None or any(r["id"] not in seen for r in items) or time.monotonic() >= deadline:
            return items
        time.sleep(_DOWNLOAD_POLL_SECONDS)


def _download_destination(task_id: Optional[str], path: Optional[str], filename: str) -> Path:
    """Resolve the save target inside the agent's working directory, the base the file tools
    use. Symlinks are resolved before the containment check, so neither ``..`` nor a link
    leads out; the page-chosen filename only ever supplies the last component."""
    from tools.file_tools_paths import _resolve_base_dir, _uses_container_paths
    task = task_id or "default"
    if _uses_container_paths(task):
        raise ValueError("Saving downloads needs a local terminal backend: the working directory "
                         "is inside a container this process cannot write to.")
    root = Path(_resolve_base_dir(task, container_paths=False)).resolve()
    name = os.path.basename(filename) or "download.bin"
    if name in (".", ".."):
        name = "download.bin"
    target = Path(os.path.expanduser(path)) if path else Path(name)
    if not target.is_absolute():
        target = root / target
    if path and (path.endswith(("/", os.sep)) or target.is_dir()):
        target = target / name
    target = target.resolve()
    if root not in target.parents:
        raise ValueError(f"Refusing to save outside the working directory {root}: {target}")
    return target


def _write_new_file(target: Path, raw: bytes, overwrite: bool) -> None:
    """Write via a temp file in the target's directory; without ``overwrite`` the final link
    fails on an existing file, so a file that appears meanwhile is not replaced either."""
    target.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=target.parent, prefix=".download-")
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(raw)
        if overwrite:
            os.replace(tmp, target)
        else:
            os.link(tmp, target)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def _save_download(session: dict[str, Any], items: list[dict[str, Any]], save: str,
                   path: Optional[str], overwrite: bool, task_id: Optional[str]) -> str:
    done = [r for r in items if not r.get("failure")]
    if save == "latest":
        record = done[-1] if done else None
    else:
        record = next((r for r in items if r["id"] == save), None)
    if record is None:
        return _fail(f"No download {save!r} in this browser session. Call browser_downloads "
                     "without arguments to list them.")
    if record.get("failure"):
        return _fail(f"Download {record['id']} failed in the browser: {record['failure']}")
    size = record.get("bytes")
    if not isinstance(size, int) or size < 0:
        return _fail(f"Download {record['id']} has no recorded size.")
    if size > _DOWNLOAD_MAX_BYTES:
        return _fail(f"Download {record['id']} is {size} bytes, over the {_DOWNLOAD_MAX_BYTES}-byte "
                     f"limit; fetch its URL with curl instead: {record.get('url')}")
    target = _download_destination(task_id, path, str(record.get("suggestedFilename") or ""))
    if target.exists() and not overwrite:
        return _fail(f"{target} exists; pass overwrite=true to replace it, or another path.")

    data = client.get(f"/tabs/{record['_tab_id']}/downloads",
                      params={**client.user_params(session), "includeData": "true", "maxBytes": str(max(size, 1))},
                      timeout=max(client.get_command_timeout(), 120))
    entry = next((d for d in data.get("downloads", []) if d.get("id") == record["id"]), None)
    if entry is None:
        return _fail(f"Download {record['id']} is gone from the browser (its tab was closed).")
    if "dataBase64" not in entry:
        reason = entry.get("readError") or entry.get("dataSkipped") or "no data returned"
        return _fail(f"Camofox could not return download {record['id']}: {reason}")
    raw = base64.b64decode(entry["dataBase64"])
    if len(raw) != size:
        return _fail(f"Download {record['id']} arrived with {len(raw)} of {size} bytes.")
    try:
        _write_new_file(target, raw, overwrite)
    except FileExistsError:
        return _fail(f"{target} exists; pass overwrite=true to replace it, or another path.")
    return json.dumps({"success": True, "path": str(target), "size": len(raw),
                       "sha256": hashlib.sha256(raw).hexdigest(), "filename": record.get("suggestedFilename"),
                       "mime": record.get("mimeType"), "url": record.get("url")}, ensure_ascii=False)


def browser_downloads(save: Optional[str] = None, path: Optional[str] = None, overwrite: bool = False,
                      task_id: Optional[str] = None) -> str:
    """List this session's browser downloads, or save one (id or ``"latest"``) under the
    working directory."""
    try:
        session = client.get_session(task_id)
        save = (save or "").strip()
        if save:
            items = _session_downloads(session)
            if items is not None and save == "latest" and all(r.get("failure") for r in items):
                items = _wait_for_new_download(session)
        else:
            items = _wait_for_new_download(session)
        if items is None:
            return _fail(client.NO_SESSION_ERROR)
        if save:
            return _save_download(session, items, save, path, bool(overwrite), task_id)
        seen = session["seen_downloads"]
        views = []
        for record in items:
            view = _download_view(record)
            view["new"] = record["id"] not in seen
            views.append(view)
        seen.update(r["id"] for r in items)
        result: dict[str, Any] = {"success": True, "downloads": views}
        if not any(v["new"] for v in views):
            result["note"] = (f"No new download within {int(_DOWNLOAD_WAIT_SECONDS)} s. A download is "
                              "listed once the browser has saved it; call again if one is still running.")
        return json.dumps(result, ensure_ascii=False)
    except requests.ConnectionError:
        return _fail(client.connection_error_message())
    except requests.HTTPError as e:
        return _fail(f"Camofox downloads request failed: {e}")
    except Exception as e:
        return _fail(str(e))


# ---- CAPTCHA ----
# A camofox-browser with the captcha plugin (POST /tabs/<id>/solve-captcha) runs a captcha solver
# (CaptchaKraken: a vision model reads each challenge, the browser clicks or drags the answer) on
# the tab's live page, holding the tab meanwhile. The server ends a solve after 120 s by closing the
# tab, and may first wait up to 35 s for the tab's lock, so the client waits longer than both.
_CAPTCHA_SOLVE_TIMEOUT_SECONDS = 180

_CAPTCHA_NEXT = {
    "solved": "The captcha accepted the answer. Submit the page's form now if it has one.",
    "no_captcha": ("No captcha widget is on the page. An invisible reCAPTCHA needs no solve: click the "
                   "page's button, and call browser_solve_captcha again only if a challenge then appears."),
    "failed": "Call browser_solve_captcha once more; if it fails again, report the captcha as the blocker.",
}
# A challenge vendor's code that drew no widget is a bot check that did not clear (Cloudflare's
# Turnstile runs invisibly and refuses this host's IP): the IP is the problem, not a captcha.
_CAPTCHA_IP_DISTRUSTED = ("No captcha widget is on the page, but {vendor} challenge code is loaded and drew none: "
                          "the site's bot check did not clear, so this host's IP is distrusted here. {next}")
# The solver's own failure (its animated-challenge step killed at its time limit, a crash); the
# server's text carries the solver's command line, which says nothing to the model.
_CAPTCHA_CRASHED = ("The captcha solver itself failed on this host (it crashed or ran out of time; a solver "
                    "problem, not this page's): do not retry; report the captcha as the blocker.")
_CRASH_MARKERS = ("Failed to execute", "Command failed", "Traceback", "/nix/store/")


def _captcha_ip_next(session: dict[str, Any], url: str) -> str:
    if not residential_available():
        return "There is no residential proxy on this host: report the site as blocked."
    egress = _session_egress(session)
    if egress != "direct":
        return (f"It is blocked through the residential proxy too (exit {egress.upper()}): try one other exit once, "
                f"{_country_call(url, _other_country(egress, url))}, else report the site as blocked.")
    return (f"Load it through the residential proxy: {_country_call(url, country_for_url(url))} (paid; this "
            "task's own context without saved logins; never for the owner's own accounts unless they asked).")


def _captcha_advice(outcome: str, reason: str, session: dict[str, Any], url: str) -> tuple[str, str]:
    """(reason as shown, next step) for a solve's outcome and the server's reason."""
    if any(m in reason for m in _CRASH_MARKERS):
        return "the solver crashed", _CAPTCHA_CRASHED
    if outcome == "no_captcha":
        m = re.search(r"; ([\w/ -]+?) code is loaded but drew no widget", reason)
        if m:
            vendor = m.group(1)
            return reason, _CAPTCHA_IP_DISTRUSTED.format(vendor=vendor, next=_captcha_ip_next(session, url))
    return reason, _CAPTCHA_NEXT.get(outcome, _CAPTCHA_NEXT["failed"])


def _json_error(resp: Optional[requests.Response]) -> Optional[str]:
    """The server's JSON ``error``, or None when the answer is not camofox JSON (e.g. Express's
    HTML 404 for a route this server does not have)."""
    try:
        data = resp.json() if resp is not None else None
    except ValueError:
        return None
    return str(data.get("error") or data) if isinstance(data, dict) else None


def browser_solve_captcha(task_id: Optional[str] = None) -> str:
    """Solve the captcha on the task's current page in the browser and report the outcome."""
    try:
        session = client.get_session(task_id)
        if not session["tab_id"]:
            return _fail(client.NO_SESSION_ERROR)
        try:
            data = client.post(client.tab_path(session, "solve-captcha"), {"userId": session["user_id"]},
                               timeout=_CAPTCHA_SOLVE_TIMEOUT_SECONDS)
        except requests.HTTPError as e:
            status = e.response.status_code if e.response is not None else None
            detail = _json_error(e.response)
            if status == 404 and detail is None:
                return _fail("This Camofox browser server has no captcha solver.")
            if status in (404, 410):
                session["tab_id"] = None
                last = _task_state(task_id).get("last_url")
                again = f'browser_navigate(url="{last}")' if last else "browser_navigate"
                return _fail(f"The browser tab is gone ({detail}); the solve may have run out of time. "
                             f"Reopen the page: {again}.")
            if detail and any(m in detail for m in _CRASH_MARKERS):
                return _fail(_CAPTCHA_CRASHED)
            return _fail(f"Captcha solve request failed (HTTP {status}): {detail or 'the server gave no reason'}")
        outcome = data.get("status") or "failed"
        result: dict[str, Any] = {"success": outcome == "solved", "status": outcome, "vendor": data.get("vendor"),
                                  "rounds": data.get("rounds"),
                                  "seconds": round((data.get("durationMs") or 0) / 1000, 1), "url": data.get("url")}
        url = str(data.get("url") or _task_state(task_id).get("last_url") or "")
        reason, result["next"] = _captcha_advice(outcome, str(data.get("reason") or ""), session, url)
        if reason:
            result["reason"] = reason[:600]
        return json.dumps(result, ensure_ascii=False)
    except requests.ConnectionError:
        return _fail(client.connection_error_message())
    except Exception as e:
        return _fail(str(e))


# ---- Schemas and registry adapters ----

BROWSER_DOWNLOADS = {
    "name": "browser_downloads",
    "description": "Files the browser downloaded: a click on a download link or button, a form whose answer is a file, or a script-started download (also in popup tabs). Without `save`: lists this session's downloads (id, filename, size, mime, url, status), waiting up to 15 s for a new one; a download appears once the browser has saved it. With `save` (an id from the list, or 'latest'): writes that file into the working directory and returns its path, size and sha256. Files over 50 MB are refused; fetch those with curl. Requires browser_navigate first.",
    "parameters": {
        "type": "object",
        "properties": {
            "save": {
                "type": "string",
                "description": "Download id from the list, or 'latest' for the newest complete download. Omit to list."
            },
            "path": {
                "type": "string",
                "description": "Target file or directory, relative to the working directory and inside it. Default: the download's filename in the working directory."
            },
            "overwrite": {
                "type": "boolean",
                "default": False,
                "description": "Replace an existing file at the target."
            }
        },
        "required": []
    }
}

BROWSER_SOLVE_CAPTCHA = {
    "name": "browser_solve_captcha",
    "description": "Solve an image CAPTCHA blocking the current page (reCAPTCHA checkbox or image grid, hCaptcha, GeeTest, Yidun, text captchas, ...) in this browser with a self-hosted vision model: it ticks the captcha checkbox, reads each challenge round and clicks or drags the answer. Takes up to 2 minutes. Returns status 'solved', 'no_captcha' or 'failed' (with reason), the vendor, rounds and seconds. After 'solved', submit the page's form if it has one. Requires browser_navigate first.",
    "parameters": {"type": "object", "properties": {}, "required": []}
}


def handle_downloads(args: dict, **kw: Any) -> str:
    save = args.get("save")
    path = args.get("path")
    return browser_downloads(None if save is None else str(save), None if path is None else str(path),
                             bool(args.get("overwrite", False)), task_id=kw.get("task_id"))


def handle_solve_captcha(args: dict, **kw: Any) -> str:
    return browser_solve_captcha(task_id=kw.get("task_id"))


# ---- Residential proxy: browser_navigate(country), block pages, the automatic switch ----
# The camofox-browser's residential plugin (../camofox-browser/residential-plugin) gives a userId
# ending in `-residential-<cc>` a browser context through the host's residential proxy, on a sticky
# exit of its own (the proxy session derived from the userId). browser_navigate's `country` moves
# the task's session onto such a userId (and 'off' back) before it navigates; omitted, the task
# keeps its egress. The userId is per TASK (client.task_user_id), so parallel children and sessions
# each get their own residential context, cookies and exit IP, and one task's 'off' closes only its
# own. The parameter exists only where the host has the proxy (RESIDENTIAL_PROXY_URL; the schema is
# chosen at registration). It replaced the separate browser_residential tool, which models rarely
# found (a deferred tool) even after a site had blocked them.
#
# Block pages: after every navigation the result is checked for an anti-bot or IP block (title and
# snapshot markers, an HTTP 403/451 main document, or a connection this host's IP got reset on or
# no answer to: no TCP connection, no TLS handshake). A
# task in a context of its own (a subagent or cron run: no saved logins) on the direct egress then
# switches to the proxy by itself, once per host, with the country of the URL's ccTLD (else
# RESIDENTIAL_PROXY_COUNTRY, else SG), and navigates once more. That switch is per HOST: only that
# host is loaded through the proxy afterwards; a navigation to another host goes back to the
# direct context, whose cookies and tab are kept meanwhile. Never for a task that filled a vault
# secret (it is logged in somewhere; a foreign residential IP risks the account), never on a site
# outage (5xx, slow pages, refused connections, DNS), a reset or silence only for a public name, at most
# HERMES_RESIDENTIAL_AUTO_PER_HOUR (60) times per agent process and rolling hour, and not for an hour
# after the proxy said its traffic is used up (402), as web_extract's automatic retry.
# HERMES_RESIDENTIAL_AUTO=0 (the browser.residentialProxy.autoFallback option) turns it off. A retry
# that fails goes back to the direct egress and its result. Every other block (the agent's shared
# logged-in profile, an explicit country, no proxy, opted out) is reported as `blocked` plus
# `next`, the exact call to make. "success" stays true: the navigation happened. A 429 is not a
# block (rate limits pass; web_extract does not count it either).
#
# A task's egress, last URL and auto-switched hosts are kept here per (profile, task), not in the
# client's session entry: a top-level session's entry is dropped after every turn (soft cleanup
# with managed persistence), and a multi-turn flow must stay on one exit and one context, so a new
# entry is put back on the task's egress (_get_session, wrapping client.get_session).

_OFF = ("off", "direct", "none")
_COUNTRY_RE = re.compile(r"[a-z]{2}")
# Two-letter TLDs sold as generic names: they say nothing about where the site's audience is.
# The same set and mapping as web_extract's (modules/browser/web-extract).
_GENERIC_TLDS = frozenset("io co ai me tv cc ly fm gg to sh so ws eu su ac".split())
_TLD_COUNTRY = {"uk": "gb"}
# Names that never leave this host's networks: single-label, local/mesh/test suffixes, IP literals
# (a machine of ours that is off is silent, not blocking).
_PRIVATE_HOST = re.compile(r"localhost|[0-9.]+|[0-9a-f:]+|[^.]+"
                           r"|.*\.(local|lan|internal|home|arpa|d|containers|wg-vault|ts\.net|onion|test|localhost)", re.I)
_TASKS: dict[tuple[str, str], dict[str, Any]] = {}
_TASKS_MAX = 1024

# Automatic switches per agent process and rolling hour (web_extract's AUTO_PER_HOUR); an explicit
# `country` is not counted. After a 402 (traffic used up) none for EXHAUSTED_LATCH seconds.
AUTO_PER_HOUR = int(os.environ.get("HERMES_RESIDENTIAL_AUTO_PER_HOUR", "60") or 60)
EXHAUSTED_LATCH = 3600
_auto_lock = threading.Lock()
_auto_times: collections.deque = collections.deque()
_exhausted_until = 0.0


def residential_available() -> bool:
    return bool(re.fullmatch(r"http://127\.0\.0\.1:[0-9]+", os.environ.get("RESIDENTIAL_PROXY_URL", "")))


def auto_fallback_enabled() -> bool:
    return os.environ.get("HERMES_RESIDENTIAL_AUTO", "1").strip().lower() not in ("0", "false", "no", "off")


def default_country() -> str:
    cc = os.environ.get("RESIDENTIAL_PROXY_COUNTRY", "").strip().lower()
    return cc if _COUNTRY_RE.fullmatch(cc) else "sg"


def country_for_url(url: str) -> str:
    """The exit country for a site: its ccTLD (co.th -> th, uk -> gb), else the host's default."""
    host = (urlsplit(url).hostname or "").lower().rstrip(".")
    tld = host.rsplit(".", 1)[-1] if "." in host else ""
    if _COUNTRY_RE.fullmatch(tld) and tld not in _GENERIC_TLDS:
        return _TLD_COUNTRY.get(tld, tld)
    return default_country()


def _take_auto_slot() -> bool:
    """Count one automatic switch against the hourly cap; False when it is used up."""
    now = time.monotonic()
    with _auto_lock:
        while _auto_times and now - _auto_times[0] >= 3600:
            _auto_times.popleft()
        if len(_auto_times) >= AUTO_PER_HOUR:
            return False
        _auto_times.append(now)
        return True


def _exhausted() -> bool:
    return time.monotonic() < _exhausted_until


def _latch_exhausted() -> None:
    global _exhausted_until
    with _auto_lock:
        _exhausted_until = time.monotonic() + EXHAUSTED_LATCH
    logger.warning("camofox: residential proxy out of traffic (402); no automatic switches for %ds", EXHAUSTED_LATCH)


def _out_of_traffic(error: str) -> bool:
    """The proxy refused for its traffic (the gateway's 402: Firefox's NS_ERROR_PROXY_PAYMENT_REQUIRED)."""
    return bool(re.search(r"payment_required|\b402\b|traffic is probably used up|used up", error, re.I))


def _task_state(task_id: Optional[str]) -> dict[str, Any]:
    from hermes_constants import hermes_home_key
    key = (hermes_home_key(), task_id or "default")
    state = _TASKS.get(key)
    if state is None:
        if len(_TASKS) >= _TASKS_MAX:  # oldest first (insertion order); tasks end, entries go stale
            for old in list(_TASKS)[: _TASKS_MAX // 4]:
                _TASKS.pop(old, None)
        # egress: the session's current one; sticky: chosen by an explicit `country` (task-wide);
        # auto_hosts: hosts switched by themselves (once each); auto_route: host -> country, those
        # loaded through the proxy now; tabs: userId -> tab of a context set aside (kept open);
        # contexts: the residential userIds made for this task; vault_used: a vault secret fill.
        state = _TASKS[key] = {"egress": "direct", "sticky": False, "last_url": "", "auto_hosts": set(),
                               "auto_route": {}, "tabs": {}, "contexts": set(), "vault_used": False}
    return state


def _delete(uid: str) -> None:
    try:
        client.delete_context(uid)
    except Exception:
        pass


def _session_egress(session: dict[str, Any]) -> str:
    m = re.search(r"-residential-([a-z]{2})$", session.get("user_id") or "")
    return m.group(1) if m else "direct"


def _residential_uid(direct: str, task_id: Optional[str], cc: str) -> str:
    base = direct if client.TASK_CONTEXT_MARK in direct else client.task_user_id(direct, task_id)
    return f"{base}-residential-{cc}"


def _reset_egress(session: dict[str, Any], task_id: Optional[str]) -> None:
    """Back on the direct context (and its tab), every residential context of the task deleted."""
    state = _task_state(task_id)
    for uid in state["contexts"] | ({session["user_id"]} if "-residential-" in session["user_id"] else set()):
        _delete(uid)
        state["tabs"].pop(uid, None)
    state["contexts"].clear()
    state["auto_route"].clear()
    if "-residential-" in session["user_id"]:
        direct = session.get("direct_user_id") or session["user_id"]
        session.update(user_id=direct, tab_id=state["tabs"].pop(direct, None))
        session.pop("direct_user_id", None)
        session.pop("last_snapshots", None)
        session.pop("known_tabs", None)
    state.update(egress="direct", sticky=False)


def _set_egress(session: dict[str, Any], task_id: Optional[str], want: str, *, keep: bool = False) -> None:
    """Move the task's session onto the residential context for ``want`` (a country) or back to
    the direct one ('direct'). The same egress again is a no-op: its context and tab stay. The
    context left is set aside with its tab (to come back to) when it is the direct one or with
    ``keep`` (the automatic per-host switch); a residential one left otherwise is deleted."""
    state = _task_state(task_id)
    if _session_egress(session) == want:
        state["egress"] = want
        return
    direct = session.get("direct_user_id") or session["user_id"]
    current = session["user_id"]
    if keep or current == direct:
        if session.get("tab_id"):
            state["tabs"][current] = session["tab_id"]
    else:
        _delete(current)
        state["tabs"].pop(current, None)
        state["contexts"].discard(current)
        for host, cc in list(state["auto_route"].items()):
            if current.endswith(f"-residential-{cc}"):
                state["auto_route"].pop(host)
    if want == "direct":
        session.update(user_id=direct, tab_id=state["tabs"].pop(direct, None))
        session.pop("direct_user_id", None)
    else:
        target = _residential_uid(direct, task_id, want)
        state["contexts"].add(target)
        session.update(user_id=target, tab_id=state["tabs"].pop(target, None), direct_user_id=direct)
    session.pop("last_snapshots", None)
    session.pop("known_tabs", None)
    state["egress"] = want


def _restore_egress(session: dict[str, Any], task_id: Optional[str]) -> dict[str, Any]:
    """A fresh session entry starts on the direct context (the client drops a top-level session's
    entry after every turn): put it back on the residential context this task is on, and on that
    context's open tab."""
    state = _TASKS.get((_home_key(), task_id or "default"))
    if state and state.get("egress", "direct") != "direct" and _session_egress(session) != state["egress"]:
        direct = session.get("direct_user_id") or session["user_id"]
        session.update(user_id=_residential_uid(direct, task_id, state["egress"]), tab_id=None, direct_user_id=direct)
        client._adopt_existing_tab(session)
    return session


_client_get_session = client.get_session


def _get_session(task_id: Optional[str]) -> dict[str, Any]:
    """client.get_session, keeping the task's egress across a new session entry; every caller
    (the tools, browser_vault's page backend, browser_tabs, browser_context) goes through it."""
    fresh = client.peek_session(task_id) is None
    session = _client_get_session(task_id)
    return _restore_egress(session, task_id) if fresh else session


client.get_session = _get_session

_client_cold_start = client._is_cold_start_tab_create_error


def _cold_start_tab_error(exc: requests.RequestException) -> bool:
    """client.create_tab posts any 5xx again as a cold start; a site that did not answer (camofox
    no-answer.patch) would cost its 30 s twice before the proxy is tried."""
    response = getattr(exc, "response", None)
    return _client_cold_start(exc) and not (response is not None and "(no_answer)" in response.text)


client._is_cold_start_tab_create_error = _cold_start_tab_error

# browser_vault's page backend (./camofox_vault.py): a secret-bearing script (a password or card
# fill, or core's value-free check before one) marks the task as logged in somewhere, so it never
# switches egress by itself (the login would be lost, and logging in again from a foreign
# residential IP is what locks accounts). __init__ imports make_page_backend after this module.
_make_page_backend = vault.make_page_backend


def _marking_page_backend():
    backend = _make_page_backend()
    for name in ("evaluate", "evaluate_in_frame"):
        inner = getattr(backend, name)

        def marked(task_id, *args, _inner=inner, secret=False, **kw):
            if secret:
                _task_state(task_id)["vault_used"] = True
            return _inner(task_id, *args, secret=secret, **kw)
        setattr(backend, name, marked)
    return backend


vault.make_page_backend = _marking_page_backend


def _home_key() -> str:
    from hermes_constants import hermes_home_key
    return hermes_home_key()


def _own_context(session: dict[str, Any]) -> bool:
    """A context without the agent's saved logins: a subagent's or cron run's own (task mark), or
    an unmanaged throwaway identity."""
    uid = session.get("direct_user_id") or session.get("user_id") or ""
    return client.TASK_CONTEXT_MARK in uid or not session.get("managed")


# Titles of anti-bot interstitials and block pages (Cloudflare, Akamai, PerimeterX, DataDome,
# Imperva, Sucuri, Vercel, DDoS-Guard, plain server denials): the whole title is the phrase, plus
# at most closing punctuation and a short " | Brand" / " - Site" suffix, so "Security Checkup",
# "Security check-in | Airline" or "Access denied (film) - Wikipedia" do not count.
_BLOCK_TITLE = re.compile(
    r"\s*(?:(?:just a moment|attention required|performing security verification|verify(?:ing)? you are (?:a )?human"
    r"|access denied|access to this page has been denied|pardon our interruption|403 forbidden"
    r"|are you a robot|checking your browser|one moment,? please|vercel security checkpoint|ddos-guard"
    r"|request blocked|you have been blocked|sorry, you have been blocked|security check|bot verification"
    r"|robot or human\??|human verification|error 1020|451 unavailable(?: for legal reasons)?)"
    r"\s*[.!?…]*\s*(?:\s[|\-–—]\s.{1,60})?"
    r"|forbidden|blocked)\s*", re.I)
# Phrases a block page shows in its body; checked only on a small page (few refs and a short
# snapshot: a block page has a handful of elements), so an article that mentions them does not count.
_BLOCK_BODY = re.compile(
    r"verify you are human|verifying you are human|performing security verification|unusual traffic"
    r"|px-captcha|captcha-delivery|datadome|checking if the site connection is secure"
    r"|sorry, you have been blocked|enable javascript and cookies to continue|needs to review the security of your connection"
    r"|access to this page has been denied|you don't have permission to access|request unsuccessful\. incapsula", re.I)
_SMALL_PAGE_ELEMENTS = 40
_SMALL_PAGE_CHARS = 3000
_WIDGET = re.compile(r"recaptcha|hcaptcha|geetest|yidun|captcha", re.I)


def detect_block(result: dict[str, Any], status: Any = None) -> Optional[str]:
    """The block's label (the page title, or the status) when a successful navigation landed on
    a block page; else None. ``status``: the main document's HTTP status, when the server said."""
    title = str(result.get("title") or "").strip()
    if _BLOCK_TITLE.fullmatch(title):
        return title
    snapshot = str(result.get("snapshot") or "")
    count = result.get("element_count")
    small = isinstance(count, int) and count <= _SMALL_PAGE_ELEMENTS and len(snapshot) < _SMALL_PAGE_CHARS
    if small and _BLOCK_BODY.search(snapshot):
        return title or "a bot check"
    if status in (403, 451):
        return f"HTTP {status}" + (f" ({title})" if title else "")
    return None


def _refused_by_site(error: str) -> Optional[str]:
    """What a navigation error says when it can be this host's IP being refused, else None: the site
    reset or closed the connection (camofox popups.patch: network_error "the connection failed
    (net_reset|net_interrupt)"), or never answered it (no-answer.patch: no TCP connection or TLS
    handshake, "(no_answer)"). Not a 5xx, a slow page, a refused connection or DNS: those are outages."""
    m = re.search(r"connection failed \((net_reset|net_interrupt|no_answer)\)", error)
    if not m or "network_error" not in error:
        return None
    return "no answer from the site" if m[1] == "no_answer" else "a connection reset"


def _cold_start_500(error: str) -> bool:
    """camofox-browser's opaque 500 (no `code`): mostly the browser still starting."""
    opaque = ("HTTP 500" in error and "Internal server error" in error) or "500 Server Error" in error
    return opaque and "code:" not in error


def _navigate_once(orig: Callable[..., str], url: str, kw: dict[str, Any]) -> dict[str, Any]:
    out = orig({"url": url}, **kw)
    try:
        data = json.loads(out)
    except (TypeError, ValueError):
        return {"success": False, "error": str(out)}
    if isinstance(data, dict) and data.get("success") is False and _cold_start_500(str(data.get("error") or "")):
        time.sleep(1)
        data = json.loads(orig({"url": url}, **kw))
    return data if isinstance(data, dict) else {"success": False, "error": str(out)}


def _country_call(url: str, cc: str) -> str:
    return f'browser_navigate(url="{url}", country="{cc.upper()}")'


def _other_country(cc: str, url: str) -> str:
    for c in (country_for_url(url), default_country(), "us", "gb", "de"):
        if c != cc:
            return c
    return "us"


_NO_TRAFFIC = ("the residential proxy is out of paid traffic: do not retry through it (no country=); go on "
               "without it and tell the user.")


def _block_next(result: dict[str, Any], session: dict[str, Any], url: str, failed: bool,
                state: Optional[dict[str, Any]] = None) -> str:
    """The exact next call for a blocked page the task did not (or could not) switch away from."""
    egress = _session_egress(session)
    widget = not failed and bool(_WIDGET.search(str(result.get("snapshot") or "")[:6000]))
    first = "browser_solve_captcha (a captcha widget is on the page); if it reports no_captcha or fails: " if widget else ""
    if egress != "direct":
        other = _other_country(egress, url)
        return (f"{first}this page is blocked through the residential proxy too (exit {egress.upper()}). Try one "
                f"other exit once: {_country_call(url, other)}; if that is blocked too, report the site as blocked.")
    if not residential_available():
        return (f"{first}this host's IP is refused and it has no residential proxy: report the site as blocked "
                "(web_extract may still read its text).")
    if _exhausted():
        return f"{first}this host's IP is refused here, and {_NO_TRAFFIC}"
    if state and state.get("vault_used"):
        return (f"{first}this host's IP is refused here. This task is logged in through the vault: do not move it "
                "to the residential proxy (the login would be lost, and a login from a foreign IP risks the "
                f"account) unless the user asked; then it is {_country_call(url, country_for_url(url))}. Else "
                "report the site as blocked.")
    return (f"{first}this host's IP is refused here. Load it through the residential proxy: "
            f"{_country_call(url, country_for_url(url))} (paid traffic; this task's own browser context without "
            "the saved logins; never for the owner's own accounts or a logged-in task unless the user asked). "
            "To read only text, web_extract this URL.")


def _route_host(session: dict[str, Any], task_id: Optional[str], state: dict[str, Any], host: str) -> None:
    """The automatic switch is per host: put the session on the residential context of ``host``
    when it was switched before, else back on the direct one (both kept with their tabs)."""
    if state["sticky"]:
        return
    want = state["auto_route"].get(host, "direct")
    if _session_egress(session) != want:
        _set_egress(session, task_id, want, keep=True)


def navigate(orig: Callable[..., str], args: dict, **kw: Any) -> str:
    """browser_navigate with `country`, the cold-start retry and block handling (see above)."""
    task_id = kw.get("task_id")
    url = str(args.get("url", ""))
    host = (urlsplit(url).hostname or "").lower().rstrip(".")
    country = args.get("country")
    want = None if country is None else str(country).strip().lower()
    try:
        if want:
            if not residential_available():
                return _fail("country needs the host's residential proxy, which this host does not have; "
                             "call browser_navigate without it.")
            if want in _OFF:
                want = "direct"
            else:
                want = _TLD_COUNTRY.get(want, want)
                if not _COUNTRY_RE.fullmatch(want):
                    return _fail("country must be a two-letter ISO code (e.g. th, us, gb, de) or 'off'")
            session = client.get_session(task_id)
            state = _task_state(task_id)
            # An explicit choice is task-wide and sticky: the automatic switch's per-host contexts
            # go; the same egress again keeps its context and tab.
            if _session_egress(session) == want:
                for uid in state["contexts"] - {session["user_id"]}:
                    _delete(uid)
                    state["tabs"].pop(uid, None)
                state["contexts"] &= {session["user_id"]}
                state["auto_route"].clear()
            else:
                _reset_egress(session, task_id)
                _set_egress(session, task_id, want)
            state["sticky"] = want != "direct"
        elif residential_available() and host:
            # (a top-level session's entry is new each turn and comes back on the task's egress)
            st = _TASKS.get((_home_key(), task_id or "default"))
            if st and not st["sticky"] and (st["auto_route"] or st["egress"] != "direct"):
                _route_host(client.get_session(task_id), task_id, st, host)
    except requests.ConnectionError:
        return _fail(client.connection_error_message())
    except Exception as e:
        return _fail(str(e))

    result = _navigate_once(orig, url, kw)
    status = result.pop("http_status", None)
    session = client.peek_session(task_id)
    if session is None:
        return json.dumps(result, ensure_ascii=False)
    state = _task_state(task_id)
    state["last_url"] = str(result.get("url") or url) if result.get("success") else (url or state["last_url"])
    error = str(result.get("error") or "")
    # A connection error to a local name or an IP literal is that server, not an IP block.
    # Neither goes to the proxy for a local name: its URL would leave for the provider.
    public = bool(host) and not _PRIVATE_HOST.fullmatch(host)
    refused = _refused_by_site(error) if result.get("success") is False and public else None
    failed = refused is not None
    block = detect_block(result, status) if result.get("success") else refused

    auto = (block and residential_available() and auto_fallback_enabled() and not want and not state["sticky"]
            and _session_egress(session) == "direct" and _own_context(session) and not state["vault_used"]
            and public and host not in state["auto_hosts"] and not _exhausted())
    capped = bool(auto) and not _take_auto_slot()
    if auto and not capped:
        state["auto_hosts"].add(host)
        cc = country_for_url(url)
        try:
            _set_egress(session, task_id, cc, keep=True)
        except Exception as e:  # health: allow BLE001 -- report the block as it is
            logger.debug("residential switch failed: %s", e)
        else:
            what = f"a block page ({block})" if not failed else f"{refused} ({error[:160]})"
            again = _navigate_once(orig, url, kw)
            again_status = again.pop("http_status", None)
            if again.get("success") is False:
                # The retry failed (the proxy's 402/502, a timeout there): back to the direct
                # context, whose tab still shows the direct result.
                reason = str(again.get("error") or "")[:240]
                # keep: another auto-routed host of this country may still use that context.
                _set_egress(session, task_id, "direct", keep=cc in state["auto_route"].values())
                if _out_of_traffic(reason):
                    _latch_exhausted()
                note = (f"This host's IP got {what}; this task's browser tried the residential proxy by itself "
                        f"(exit {cc.upper()}) and the residential retry failed too ({reason}); back on the direct "
                        "egress.")
                result["note"] = note
                if result.get("success") and block and not failed:
                    result["blocked"] = block
                result["next"] = (_NO_TRAFFIC if _out_of_traffic(reason) else
                                  f"the residential proxy could not load it either: try one other exit once, "
                                  f"{_country_call(url, _other_country(cc, url))}, else report the site as blocked.")
            else:
                state["auto_route"][host] = cc
                again_block = detect_block(again, again_status) if again.get("success") else None
                outcome = (f"the page is still blocked there ({again_block})" if again_block
                           else "the page loaded through it")
                result = again
                result["note"] = (
                    f"This host's IP got {what}; this task's browser switched to the residential proxy by itself "
                    f"for {host} (exit {cc.upper()}, paid traffic) and {outcome}. It is a separate browser context "
                    "of this task: the cookies, logins and form input of the direct context are not carried over. "
                    f"From now on browser_navigate loads only {host} through it; a navigation to another host goes back "
                    f'to the direct context (its cookies and tab are kept). browser_navigate(url="{url}", '
                    'country="off") stops it.')
                if again_block:
                    result["blocked"] = again_block
                    result["next"] = _block_next(again, session, url, False, state)
                state["last_url"] = str(result.get("url") or url)
            block = None
    if block:
        if result.get("success"):
            result["blocked"] = block
        result["next"] = _block_next(result, session, url, failed, state)
        if capped:
            result["next"] = (f"(the automatic residential switches of this agent are used up for this hour, "
                              f"{AUTO_PER_HOUR}) " + result["next"])

    if residential_available():
        egress = _session_egress(session)
        result["egress"] = "direct" if egress == "direct" else f"residential {egress.upper()}"
    return json.dumps(result, ensure_ascii=False)


NAVIGATE_COUNTRY = {
    "type": "string",
    "description": (
        "Load the page through this host's paid residential proxy, from a home IP in this country "
        "(two-letter code: th, us, de, ...), in this task's own browser context (no saved logins) on an "
        "exit IP that stays the same for the task; 'off' returns to the direct egress. Omit it to keep the "
        "task's current egress. Use it when a site blocks the browser (a 'Just a moment' or 'Access denied' "
        "page, 403, a captcha the solver finds no widget for, a region block); the result's `next` names "
        "the call. Never for the owner's own accounts unless they asked."),
}


def navigate_schema(schema: dict) -> dict:
    """browser_navigate's schema, with `country` when the host has the proxy."""
    if not residential_available():
        return schema
    out = copy.deepcopy(schema)
    out["parameters"]["properties"]["country"] = dict(NAVIGATE_COUNTRY)
    out["description"] = out["description"] + (
        " The result's `egress` says how the page was fetched; `blocked` and `next` mean the site refused "
        "this browser and name the next call.")
    return out


# ---- Error texts every browser tool shares ----
# The client's "No browser session" and the tools' "The browser tab is gone" made the model look
# up the URL it had been on (a turn) or give up; both now carry the last URL this task saw.

def _hint_error(message: str, task_id: Optional[str]) -> Optional[str]:
    state = _TASKS.get((_home_key(), task_id or "default")) or {}
    last = state.get("last_url") or ""
    if message.startswith("No browser session"):
        if last:
            return (f"This task's browser tab is closed (the page was {last}). Reopen it: "
                    f'browser_navigate(url="{last}"); element refs and form input from before are lost.')
        return ("This task has no browser tab yet (subagents and scheduled jobs get a browser context of "
                "their own, without the parent's tabs). Call browser_navigate first.")
    if message.startswith("The browser tab is gone"):
        where = f'browser_navigate(url="{last}")' if last else "browser_navigate with the page's URL"
        return (f"The browser tab is gone (the server reaped or restarted it). Reopen it: {where}; "
                "element refs and form input are lost.")
    return None


def with_hints(handler: Callable[..., str]) -> Callable[..., str]:
    """A browser tool's handler with the shared error texts."""
    def wrapped(args: dict, **kw: Any) -> str:
        task_id = kw.get("task_id")
        out = handler(args, **kw)
        try:
            data = json.loads(out) if isinstance(out, str) else None
        except ValueError:
            return out
        if isinstance(data, dict) and isinstance(data.get("error"), str):
            better = _hint_error(data["error"], task_id)
            if better:
                data["error"] = better
                return json.dumps(data, ensure_ascii=False)
        return out
    return wrapped


def on_session_end(task_id: Optional[str] = None, session_id: Optional[str] = None, **_: Any) -> None:
    """A subagent's or cron run's turn end ends the task (its contexts are deleted then too); a
    top-level session keeps its egress across turns."""
    isolated = getattr(client, "_isolated_by_default", None)
    if (task_id or session_id) and isolated is not None and isolated():
        # the residential contexts set aside for a host (the session's current ones go with
        # camofox_tools.cleanup_task)
        state = _TASKS.get((_home_key(), task_id or session_id)) or {}
        for uid in state.get("contexts", ()):
            if client.owned_context(uid):
                _delete(uid)
        forget_task(task_id or session_id)


def on_session_finalize(session_id: Optional[str] = None, **_: Any) -> None:
    if session_id:
        forget_task(session_id)


def forget_task(task_id: Optional[str]) -> None:
    """The task ended: its egress, last URL and switched hosts go with its contexts."""
    _TASKS.pop((_home_key(), task_id or "default"), None)


def extend_tool(schema: dict, handler: Callable[..., str]) -> tuple[dict, Callable[..., str]]:
    """The schema and handler __init__ registers for one of the plugin's own browser tools."""
    if schema.get("name") == "browser_navigate":
        def nav(args: dict, **kw: Any) -> str:
            return navigate(handler, args, **kw)
        return navigate_schema(schema), with_hints(nav)
    return schema, with_hints(handler)

# ---- Browser context per task ----
# client.get_session gives delegate_task children and cron runs a context of their own; this tool
# is the explicit switch: 'shared' joins the profile's persistent context (its saved logins, shared
# with the agent's other sessions), 'own' a context of this task only (deleted at task end).

def browser_context(context: Optional[str], task_id: Optional[str] = None) -> str:
    try:
        want = (context or "").strip().lower()
        if want not in ("own", "shared"):
            return _fail("context must be 'own' or 'shared'")
        session = client.get_session(task_id)
        profile = session.get("profile_user_id")
        if not session.get("managed") or not profile:
            return _fail("This browser has no persistent profile context; every task already has its own.")
        _reset_egress(session, task_id)
        current = session["user_id"]
        target = profile if want == "shared" else client.task_user_id(profile, task_id)
        if current != target and client.owned_context(current):
            try:
                client.delete_context(current)
            except Exception:
                pass
        session.update(user_id=target, tab_id=None)
        session.pop("direct_user_id", None)
        note = ("This task now browses in the agent's shared profile: its saved logins and cookies, also "
                "used by the agent's other sessions. Changes here (logins, logouts) reach them too."
                if want == "shared" else
                "This task now browses in a context of its own: no saved logins, nothing shared with other "
                "tasks; it is deleted when the task ends.")
        return json.dumps({"success": True, "context": want, "note": note + " Call browser_navigate again."})
    except requests.ConnectionError:
        return _fail(client.connection_error_message())
    except Exception as e:
        return _fail(str(e))


BROWSER_CONTEXT = {
    "name": "browser_context",
    "description": (
        "Choose this task's browser context. Subagents and scheduled jobs start in a context of their "
        "own (no saved logins, nothing shared with parallel tasks). 'shared' joins the agent's persistent "
        "browser profile with its saved logins (use it only when the task needs one of those logins; "
        "other sessions using it see the same cookies). 'own' switches to a private context. Open tabs "
        "of the old context are left; call browser_navigate afterwards."),
    "parameters": {
        "type": "object",
        "properties": {
            "context": {"type": "string", "enum": ["own", "shared"],
                        "description": "'own' (private to this task) or 'shared' (the agent's saved logins)."}
        },
        "required": ["context"]
    }
}


def handle_context(args: dict, **kw: Any) -> str:
    return browser_context(args.get("context"), task_id=kw.get("task_id"))
