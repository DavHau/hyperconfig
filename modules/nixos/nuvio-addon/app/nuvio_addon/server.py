"""The add-on server (aiohttp), started by systemd with two sockets
(../../default.nix): `addon` (nginx's short host, tv.davhau.com: the
add-on, the per-person playback paths and nginx's auth subrequest) and
`page` (the gated /setup/ page on Webtor's site; nginx passes the
signed-in account as X-Nuvio-Account). Account headers are read on the
page socket only.

Add-on routes, all under /<code>/ (unknown and revoked codes: the same 404):
  manifest.json, catalog/<type>/<id>[/<extra>].json, meta/<type>/<id>.json,
  stream/<type>/<id>.json, subtitles/<type>/<id>[/<extra>].json
  local/manifest.json, local/stream/<type>/<id>.json: the "Local torrent"
                           add-on (Webtor's releases as infoHash streams for
                           the app's own torrent engine, every person)
  play/<webtor JWT>        -> Webtor's /resolve, then 302 to f/<blob>/<name>;
                           while Webtor still fetches the torrent, 302 to
                           itself (?w=<n>, PLAY_WAITS times, then 404)
  d/<job>/<playlist>.m3u8  -> a dub playlist, its URLs per person
  sub/<job>.<tha|eng>.srt  -> subtitle-ai's file
  f/... and d/<job>/<track>/<segment>: nginx streams them after asking
  GET /auth (X-Original-URI), which answers the upstream path in
  X-Nuvio-Upstream.
/kodi/... (HTTP Basic, the code as password): the vault as folders, kodi.py.

Backends through the nginx gateway on loopback (`gateway`): /webtor/
(Webtor's add-on), /subs/ (subtitle-ai), /dub/ (dubd); Cinemeta and
OpenSubtitles v3 on the internet. Each with its own timeout, all at once;
a backend that fails or is slow is left out of that answer and logged
(its name and the error class only: their URLs hold tokens).

Watched films: Nuvio asks every subtitle add-on when its player opens,
whatever it streams from, the device's own torrent engine included (its
source: PlayerRuntimeControllerObservers.kt, PlayerScreenRuntimeEffects.kt).
Webtor never sees the latter, so `opened` logs the vault's torrents of that
title for the vault's cleaner (../../../webtor/vault-gc.nix): infohashes of
vault films only, never the account or the title. Lists of streams say
nothing about watching and are not logged."""

from __future__ import annotations

import argparse
import asyncio
import base64
import hmac
import ipaddress
import json
import logging
import os
import re
import signal
import socket
import sys
import time
from urllib.parse import parse_qs, quote, unquote

import aiohttp
import aiohttp.abc
import aiohttp.resolver
from aiohttp import web

from . import core, kodi, page
from .state import State

log = logging.getLogger("nuvio-addon")

NOT_FOUND = "not found\n"
JSON_HEADERS = {"Access-Control-Allow-Origin": "*", "Referrer-Policy": "no-referrer", "X-Content-Type-Options": "nosniff"}

# a code typed on a TV remote may come in capitals (TV keyboards start
# there): the add-on routes fold it to lower case before the lookup, so the
# accepted codes stay exactly ALPHABET^CODE_LEN (capital I, L, O and the
# digits 0 and 1 fold to characters outside the alphabet: 404 as before).
# nginx's streamed paths (f/, d/<job>/<track>/) and /auth stay lower case.
ADDON_ROUTE = re.compile(
    r"^/(?P<code>[A-Za-z0-9]{1,32})(?:/(?P<rest>.*))?$"
)
RESOURCE = re.compile(
    r"(?P<res>catalog|meta|stream|subtitles)/(?P<type>[a-z]{1,10})/(?P<id>[^/]{1,200})(?:/(?P<extra>[^/]{1,1024}))?\.json"
)
# a player's request, whatever its extra segment looks like
PLAYER = re.compile(r"(?:local/)?subtitles/(?P<type>[a-z]{1,10})/(?P<id>[^/]{1,200})(?:/.*)?\.json", re.S)
PLAYLIST = re.compile(r"d/(?P<job>\d{1,9})/(?P<name>master|video|dub)\.m3u8")
SEGMENT = re.compile(r"d/(?P<job>\d{1,9})/(?P<track>video|dub)/(?P<file>[A-Za-z0-9._-]{1,128}\.(?:m4s|mp4))")
SUBFILE = re.compile(r"sub/(?P<job>[0-9a-f]{32})\.(?P<v>tha|eng)\.srt")
FILE = re.compile(r"f/(?P<blob>[A-Za-z0-9_-]{40,4096})/(?P<name>[^/]{1,1024})")


OPENED_TRIES = 60  # one a minute
# in Webtor's vault catalogue, but not in the title's streams: a source of
# Webtor's list may have failed (it does not say so; what it could not
# identify it tries again after 5 min), or only another season is stored.
# Each try may be a search, so they are 2, 4, 8 and 16 min apart
OPENED_TRIES_ABSENT = 5
OPENED_MAX = 200


def new_opened() -> dict:
    """Tries without an answer, tries without the vault's films, minutes to
    the next try, whether a search was made for a title that is not in the
    vault's catalogue, and what is logged."""
    return {"silent": 0, "absent": 0, "wait": 1, "searched": False, "logged": set()}


def record(line: str) -> None:
    """A line for the vault's cleaner, which reads this unit's journal (level
    debug: nothing for people). An infohash at most, never who or what."""
    print(f"<7>{line}", file=sys.stderr, flush=True)


def read_secret(path: str) -> str:
    with open(path) as f:
        return f.read().strip()


def not_found() -> web.Response:
    return web.Response(status=404, text=NOT_FOUND, headers={"Cache-Control": "no-store"})


def jresp(obj, cache: str = "no-store") -> web.Response:
    h = dict(JSON_HEADERS)
    h["Cache-Control"] = cache
    return web.json_response(obj, headers=h)


def manifest_resp(request: web.Request, obj) -> web.Response:
    """A manifest: always revalidated (Nuvio's OkHttp cache honours HTTP
    caching; it re-fetches an installed manifest only on a cold start), with
    an ETag of the body and 304 on a match."""
    body = json.dumps(obj).encode()
    tag = core.etag(body)
    h = dict(JSON_HEADERS)
    h["Cache-Control"] = "no-cache"
    h["ETag"] = tag
    if core.etag_matches(request.headers.get("If-None-Match"), tag):
        return web.Response(status=304, headers=h)
    return web.Response(body=body, content_type="application/json", headers=h)


def public_address(addr: str) -> bool:
    try:
        ip = ipaddress.ip_address(addr.split("%", 1)[0])
    except ValueError:
        return False
    if isinstance(ip, ipaddress.IPv6Address):
        # IPv4 embedded in IPv6 (mapped, compatible, NAT64, 6to4): judge the IPv4
        if ip.ipv4_mapped is not None:
            ip = ip.ipv4_mapped
        elif ip.sixtofour is not None:
            ip = ip.sixtofour
        elif any(ip in n for n in _EMBEDDED_V4_NETS):
            ip = ipaddress.IPv4Address(int(ip) & 0xFFFFFFFF)
    return ip.is_global and not ip.is_multicast


_EMBEDDED_V4_NETS = tuple(ipaddress.IPv6Network(n) for n in ("::/96", "64:ff9b::/96", "64:ff9b:1::/48"))


# How often play/ sends a player back to itself: with Webtor's 10 s per
# request about 50 s in all. mpv follows 8 redirects, the file link is one.
# The parameter is not called t, e, token or the like: Nuvio reads those as
# an expiring link and reloads the stream list.
PLAY_WAITS = 4
PLAY_HOLD = 10  # seconds each wait takes at least
GAVE_UP = 10  # seconds


class PublicResolver(aiohttp.abc.AbstractResolver):
    """aiohttp's resolver, keeping only public addresses: a name of an
    internet add-on (or of a redirect, core.redirect_target) that resolves
    to loopback, the LAN or the tunnel's own net is not dialled. IP
    literals skip resolvers in aiohttp: redirect_target refuses them."""

    def __init__(self) -> None:
        self.inner = aiohttp.resolver.DefaultResolver()

    async def resolve(self, host: str, port: int = 0, family: socket.AddressFamily = socket.AF_INET):
        out = [r for r in await self.inner.resolve(host, port, family) if public_address(r["host"])]
        if not out:
            # a host name is no secret (the URLs' tokens never reach here)
            log.warning("internet backend: %s resolves to no public address, not dialled", host)
            raise OSError(f"no public address for {host}")
        return out

    async def close(self) -> None:
        await self.inner.close()


class App:
    def __init__(self, cfg: dict, cred: str):
        self.cfg = cfg
        master = bytes.fromhex(read_secret(os.path.join(cred, "key")))
        if len(master) < 32:
            raise SystemExit("nuvio-addon: the key is shorter than 32 bytes")
        self.code_key = core.derive(master, "code")
        self.blob_key = core.derive(master, "blob")[:32]
        self.csrf_key = core.derive(master, "csrf")
        self.tok_webtor = read_secret(os.path.join(cred, "webtor-token"))
        self.tok_subs = read_secret(os.path.join(cred, "subs-token"))
        self.tok_dub = read_secret(os.path.join(cred, "dub-token"))
        for name, t in (("webtor", self.tok_webtor), ("subs", self.tok_subs), ("dub", self.tok_dub)):
            if not re.fullmatch(r"[0-9a-fA-F-]{32,64}", t):
                raise SystemExit(f"nuvio-addon: the {name} token has an unexpected format")
        self.state = State(os.path.join(cfg["stateDir"], "state.json"), self.code_key)
        self.gw = cfg["gateway"].rstrip("/")
        self.short = cfg["shortBase"].rstrip("/")
        self.webtor_host = cfg["webtorHost"]
        self.t = cfg["timeouts"]
        self.http: aiohttp.ClientSession | None = None
        self.net: aiohttp.ClientSession | None = None
        self.resolved: dict[str, tuple[float, tuple[str, str, str]]] = {}
        self.gave_up: dict[str, float] = {}  # play/: JWT -> until when
        self.cinemeta_catalogs: tuple[float, list | None] = (0.0, None)
        # Cinemeta's runtime per IMDb id (the bitrate estimate in stream rows)
        self.runtimes: dict[str, tuple[float, float | None]] = {}
        self.tasks: set[asyncio.Task] = set()
        self.misses = 0
        # titles whose player was opened and whose vault films are not logged
        # yet: "type/id" -> new_opened(); on disk, so a restart loses none
        self.opened_path = os.path.join(cfg["stateDir"], "opened.json")
        self.pending: dict[str, dict] = self.load_opened()
        self.looking: set[str] = set()
        self.lookups = asyncio.Semaphore(4)
        self.alive = 0.0
        self.kodi = kodi.Library(os.path.join(cfg["stateDir"], "kodi.json"))
        self.kodi_at = -1e9  # last try to read the vault's list
        self.kodi_task: asyncio.Task | None = None

    async def start(self, _app) -> None:
        self.http = aiohttp.ClientSession(
            headers={"User-Agent": "nuvio-addon/1.0"},
            connector=aiohttp.TCPConnector(limit=64, ttl_dns_cache=300),
        )
        # Cinemeta and OpenSubtitles only: names resolve to public
        # addresses only, no cookies (redirects are followed by hand in
        # fetch(), see core.redirect_target)
        self.net = aiohttp.ClientSession(
            headers={"User-Agent": "nuvio-addon/1.0"},
            connector=aiohttp.TCPConnector(limit=32, ttl_dns_cache=300, resolver=PublicResolver()),
            cookie_jar=aiohttp.DummyCookieJar(),
        )
        self.bg = asyncio.create_task(self.housekeeping())

    async def stop(self, _app) -> None:
        self.bg.cancel()
        self.state.flush()
        if self.http:
            await self.http.close()
        if self.net:
            await self.net.close()

    async def housekeeping(self) -> None:
        while True:
            # the cleaner's place in this journal must not rotate away
            if time.monotonic() - self.alive >= 3600 or not self.alive:
                self.alive = time.monotonic()
                record("recording what is opened")
            self.look_up_due()
            await asyncio.sleep(60)
            try:
                self.state.flush()
            except OSError as e:
                log.error("state: cannot write (%s)", type(e).__name__)
            if self.misses:
                log.warning("%d requests with an unknown or revoked code in the last minute", self.misses)
                self.misses = 0
            now = time.time()
            self.resolved = {k: v for k, v in self.resolved.items() if v[0] > now}
            self.gave_up = {k: v for k, v in self.gave_up.items() if v > now}
            self.runtimes = {k: v for k, v in self.runtimes.items() if v[0] > now}

    # --- what was opened, for the vault's cleaner ------------------------

    def load_opened(self) -> dict[str, dict]:
        try:
            with open(self.opened_path) as f:
                return {k: new_opened() for k in json.load(f) if isinstance(k, str)}
        except FileNotFoundError:
            return {}
        except (OSError, ValueError, TypeError):
            record("opened infohash=unknown")
            return {}

    def save_opened(self) -> None:
        try:
            tmp = self.opened_path + ".tmp"
            with open(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
                json.dump(sorted(self.pending), f)
            os.replace(tmp, self.opened_path)
        except OSError as e:
            log.error("opened titles: cannot write (%s)", type(e).__name__)

    def opened(self, type_: str, id_: str) -> None:
        """A player was opened on this title."""
        if id_.startswith("wtv:"):
            record(f"opened infohash={id_[4:44]}")
            return
        key = f"{type_}/{id_}"
        if not id_.startswith("tt"):
            return
        if key in self.pending:
            # opened again: its tries begin again
            self.pending[key].update(absent=0, wait=1, searched=False)
            return
        if len(self.pending) >= OPENED_MAX:
            record("opened infohash=unknown")
            return
        self.pending[key] = new_opened()
        self.save_opened()
        self.look_up(key)

    def look_up_due(self) -> None:
        """Once a minute."""
        for key, p in list(self.pending.items()):
            if p["wait"] > 1:
                p["wait"] -= 1
            else:
                self.look_up(key)

    def look_up(self, key: str) -> None:
        if key not in self.looking:
            self.looking.add(key)
            t = asyncio.ensure_future(self.log_opened(key))
            self.tasks.add(t)
            t.add_done_callback(lambda t: (self.looking.discard(key), self.tasks.discard(t), t.cancelled() or t.exception()))

    async def log_opened(self, key: str) -> None:
        """Tried again until Webtor names the title's vault films.
        No answer and an answer without them are counted apart: after
        OPENED_TRIES without an answer the cleaner is told that it is not
        known which film was opened."""
        p = self.pending[key]
        try:
            async with self.lookups:
                answer = await self.vault_films(*key.split("/", 1), p)
        except Exception as e:
            log.error("opened titles: lookup failed (%s)", type(e).__name__)
            answer = None
        if answer is None:
            p["silent"] += 1
            p["wait"] = 1
            if p["silent"] < OPENED_TRIES:
                return
            found, sure = {"unknown"}, True
        else:
            found, sure = answer
        for h in sorted(found - p["logged"]):
            record(f"opened infohash={h}")
        p["logged"] |= found
        if not sure:
            p["absent"] += 1
            p["wait"] = 2 ** p["absent"]
            if p["absent"] < OPENED_TRIES_ABSENT:
                return
        del self.pending[key]
        self.save_opened()

    async def vault_films(self, type_: str, id_: str, p: dict) -> tuple[set[str], bool] | None:
        """The infohashes of the title's films in the vault, and whether that
        is all (else ask again); None when Webtor does not say. A title that
        is not in the vault costs no search, or one while the vault holds a
        film Webtor cannot name."""
        ids = set()
        for t in ("movie", "series"):
            d = await self.fetch("webtor", self.webtor_url(f"catalog/{t}/{core.VAULT_ID}.json"), self.t["webtor"])
            if not isinstance(d, dict) or not isinstance(d.get("metas"), list):
                return None
            ids |= {str(m.get("id")) for m in d["metas"] if isinstance(m, dict)}
        unnamed = {i[4:44] for i in ids if i.startswith("wtv:")}
        named = id_.split(":", 1)[0] in ids
        if not named and not unnamed:
            return set(), True
        if not named and p["searched"]:
            return set(), False
        d = await self.fetch("webtor", self.webtor_url(f"stream/{type_}/{quote(id_, safe=':')}.json"), self.t["webtor"])
        if not isinstance(d, dict) or not isinstance(d.get("streams"), list):
            return None
        p["searched"] = p["searched"] or not named
        return core.vault_hashes(d["streams"], unnamed, named)

    # --- backends -------------------------------------------------------

    async def fetch(self, name: str, url: str, timeout: float, kind: str = "json", internet: bool = False):
        """GET a backend; None (logged) on any failure. The loopback
        backends (`internet` false) never follow a redirect: Webtor's are
        signed file links, handled in play(). Cinemeta and OpenSubtitles
        (`internet`) follow up to core.MAX_REDIRECTS that pass
        core.redirect_target, through the public-only session."""
        session = self.net if internet else self.http
        try:
            async with asyncio.timeout(timeout):
                for hop in range(core.MAX_REDIRECTS + 1):
                    async with session.get(url, timeout=aiohttp.ClientTimeout(total=timeout), allow_redirects=False) as r:
                        if internet and r.status in core.REDIRECT_STATUS:
                            nxt = core.redirect_target(r.headers.get("Location", ""), url, self.cfg.get("redirectDomains", []))
                            if nxt is None:
                                log.warning("backend %s: HTTP %d to a refused location", name, r.status)
                                return None
                            if hop == core.MAX_REDIRECTS:
                                log.warning("backend %s: more than %d redirects", name, core.MAX_REDIRECTS)
                                return None
                            url = nxt[0]
                            continue
                        if r.status != 200:
                            log.warning("backend %s: HTTP %d", name, r.status)
                            return None
                        if kind == "text":
                            return await r.text()
                        return await r.json(content_type=None)
        except TimeoutError:
            log.warning("backend %s: no answer within %.0f s", name, timeout)
        except Exception as e:  # noqa: BLE001 - one failing backend never fails the answer
            log.warning("backend %s: %s", name, type(e).__name__)
        return None

    def webtor_url(self, path: str) -> str:
        return f"{self.gw}/webtor/token/{self.tok_webtor}/stremio/{path}"

    async def cinemeta_manifest_catalogs(self) -> list | None:
        exp, cats = self.cinemeta_catalogs
        if time.time() < exp:
            return cats
        m = await self.fetch("cinemeta", f"{self.cfg['cinemetaUrl']}/manifest.json", self.t["internet"], internet=True)
        cats = m.get("catalogs") if isinstance(m, dict) and isinstance(m.get("catalogs"), list) else None
        # an hour when it answered, a minute when it did not
        self.cinemeta_catalogs = (time.time() + (3600 if cats else 60), cats)
        return cats

    # --- the add-on --------------------------------------------------------

    def lookup(self, code: str):
        r = self.state.resolve(code)
        if r is None:
            self.misses += 1
        return r

    async def addon(self, request: web.Request) -> web.StreamResponse:
        if request.method not in ("GET", "HEAD"):
            return not_found()
        raw = request.raw_path.split("?", 1)[0]
        if raw == "/auth":
            return await self.auth(request)
        if raw.startswith("/kodi/"):
            return await self.kodi_request(request, raw[len("/kodi/"):])
        m = ADDON_ROUTE.match(raw)
        if not m:
            return not_found()
        code = m.group("code").lower()
        who = self.lookup(code)
        if who is None:
            return not_found()
        account, nonce = who
        self.state.touch(account)
        base = f"{self.short}/{code}"
        rw = core.Rewriter(base, self.tok_webtor, self.tok_subs, self.tok_dub)
        rest = m.group("rest")
        # Stremio clients and people add a trailing slash now and then
        if rest is not None and rest.endswith(".json/"):
            rest = rest[:-1]
        if rest in (None, ""):
            h = {"Cache-Control": "no-store", "Content-Security-Policy": page.OPEN_CSP, "Referrer-Policy": "no-referrer", "X-Content-Type-Options": "nosniff"}
            return web.Response(text=page.open_page(base), content_type="text/html", headers=h)
        if rest == "manifest.json":
            name = self.cfg.get("addonName", core.DEFAULT_NAME)
            return manifest_resp(request, core.manifest(name, await self.cinemeta_manifest_catalogs()))
        # the Local torrent add-on: its own base (Nuvio keys add-ons by base
        # URL and groups streams by add-on name), streams only
        if rest == "local/manifest.json":
            return manifest_resp(request, core.local_manifest())
        o = PLAYER.fullmatch(rest)
        if o and request.method == "GET" and core.TYPE_RE.fullmatch(o.group("type")) and core.valid_id(unquote(o.group("id"))):
            self.opened(o.group("type"), unquote(o.group("id")))
        if rest.startswith("local/"):
            r = RESOURCE.fullmatch(rest[6:])
            if not r or not core.TYPE_RE.fullmatch(r.group("type")):
                return not_found()
            extra = r.group("extra")
            if r.group("res") != "subtitles" and (r.group("res") != "stream" or extra is not None):
                return not_found()
            if extra is not None and not core.valid_extra(extra):
                return not_found()
            id_ = unquote(r.group("id"))
            if not core.valid_id(id_) or id_.startswith("wt-"):
                return not_found()
            if r.group("res") == "subtitles":
                return jresp({"subtitles": []})
            return await self.local_streams(r.group("type"), id_)
        r = RESOURCE.fullmatch(rest)
        if r:
            return await self.resource(rw, r)
        p = PLAYLIST.fullmatch(rest)
        if p:
            return await self.playlist(rw, p)
        s = SUBFILE.fullmatch(rest)
        if s:
            return await self.subfile(s)
        if rest.startswith("play/"):
            return await self.play(account, nonce, base, rest[5:], request.query.get("w", ""))
        return not_found()

    async def resource(self, rw: core.Rewriter, r) -> web.Response:
        res, type_ = r.group("res"), r.group("type")
        id_ = unquote(r.group("id"))
        extra = r.group("extra")
        if not core.TYPE_RE.fullmatch(type_) or (extra is not None and not core.valid_extra(extra)):
            return not_found()
        ext = f"/{extra}" if extra else ""
        if res == "catalog":
            return await self.catalog(rw, type_, id_, ext)
        if not core.valid_id(id_):
            return not_found()
        if res == "meta":
            return await self.meta(rw, type_, id_)
        if res == "stream":
            return await self.streams(rw, type_, id_)
        return await self.subtitles(rw, type_, id_, ext)

    async def catalog(self, rw, type_, id_, ext) -> web.Response:
        if id_ == core.VAULT_ID:
            d = await self.fetch("webtor", self.webtor_url(f"catalog/{type_}/{core.VAULT_ID}{ext}.json"), self.t["webtor"])
        elif id_.startswith(core.CINEMETA_PREFIX) and id_[len(core.CINEMETA_PREFIX):] in core.CINEMETA_CATALOGS:
            cid = id_[len(core.CINEMETA_PREFIX):]
            d = await self.fetch("cinemeta", f"{self.cfg['cinemetaUrl']}/catalog/{type_}/{cid}{ext}.json", self.t["internet"], internet=True)
        else:
            return not_found()
        metas = rw.clean(d.get("metas", [])) if isinstance(d, dict) and isinstance(d.get("metas"), list) else []
        return jresp({"metas": metas}, "private, max-age=600" if metas else "no-store")

    async def meta(self, rw, type_, id_) -> web.Response:
        if id_.startswith("tt"):
            d = await self.fetch("cinemeta", f"{self.cfg['cinemetaUrl']}/meta/{type_}/{quote(id_, safe=':')}.json", self.t["internet"], internet=True)
        else:
            d = await self.fetch("webtor", self.webtor_url(f"meta/{type_}/{quote(id_, safe=':')}.json"), self.t["webtor"])
        meta = d.get("meta") if isinstance(d, dict) else None
        if not isinstance(meta, dict) or rw.tainted(meta):
            return jresp({"meta": None})
        return jresp({"meta": meta}, "private, max-age=3600")

    async def runtime(self, type_: str, id_: str) -> float | None:
        """The title's runtime in minutes from Cinemeta (a series' is one
        episode's), cached a day (a miss ten minutes); None for non-IMDb ids
        or when Cinemeta does not say."""
        imdb = id_.split(":", 1)[0]
        if not imdb.startswith("tt"):
            return None
        key = f"{type_}/{imdb}"
        hit = self.runtimes.get(key)
        if hit and hit[0] > time.time():
            return hit[1]
        d = await self.fetch("cinemeta", f"{self.cfg['cinemetaUrl']}/meta/{type_}/{imdb}.json", self.t["runtime"], internet=True)
        meta = d.get("meta") if isinstance(d, dict) else None
        mins = core.runtime_minutes(meta.get("runtime")) if isinstance(meta, dict) else None
        self.runtimes[key] = (time.time() + (86400 if mins else 600), mins)
        return mins

    async def streams(self, rw, type_, id_) -> web.Response:
        qid = quote(id_, safe=":")
        rt = self.runtime_task(type_, id_)
        jobs = [self.fetch("webtor", self.webtor_url(f"stream/{type_}/{qid}.json"), self.t["webtor"])]
        if id_.startswith("tt"):
            jobs.append(self.fetch("dubs", f"{self.gw}/dub/addon/{self.tok_dub}/stream/{type_}/{qid}.json", self.t["dub"]))
        got = await asyncio.gather(*jobs)
        minutes = await self.runtime_for(rt, got[0])
        episode = id_.count(":") == 2

        def items(d, fix):
            if not isinstance(d, dict) or not isinstance(d.get("streams"), list):
                return []
            # only entries we could rewrite onto the person's path: nothing
            # else of a backend (another URL, a bare infoHash) reaches the app
            return [x for x in (fix(s) for s in d["streams"] if isinstance(s, dict)) if x and str(x.get("url", "")).startswith(rw.base + "/")]

        webtor = [core.present_stream(s, minutes, episode) for s in items(got[0], rw.webtor_stream)]
        dubs = items(got[1], rw.dub_stream) if len(got) > 1 else []
        return jresp({"streams": core.merge_streams(webtor, dubs)})

    def runtime_task(self, type_: str, id_: str) -> asyncio.Task:
        rt = asyncio.ensure_future(self.runtime(type_, id_))
        # a strong reference while it runs on past this request
        self.tasks.add(rt)
        rt.add_done_callback(lambda t: (self.tasks.discard(t), t.cancelled() or t.exception()))
        return rt

    async def runtime_for(self, rt: asyncio.Task, webtor) -> float | None:
        """The runtime only refines the rows: at most a second past Webtor's
        answer (it keeps loading into the cache for the next list)."""
        if isinstance(webtor, dict) and webtor.get("streams"):
            done, _ = await asyncio.wait({rt}, timeout=1)
            if done and not rt.cancelled() and rt.exception() is None:
                return rt.result()
        return None

    async def local_streams(self, type_: str, id_: str) -> web.Response:
        """The Local torrent add-on's list: Webtor's releases (vault rows and
        indexer results, its order) as infoHash streams for the app's own
        engine (core.local_stream). Nothing of Webtor's links reaches the
        app, only infohashes, file indexes and public trackers."""
        qid = quote(id_, safe=":")
        rt = self.runtime_task(type_, id_)
        d = await self.fetch("webtor", self.webtor_url(f"stream/{type_}/{qid}.json"), self.t["webtor"])
        minutes = await self.runtime_for(rt, d)
        episode = id_.count(":") == 2
        rw = core.Rewriter("", self.tok_webtor, self.tok_subs, self.tok_dub)
        out, seen = [], set()
        raw = d.get("streams") if isinstance(d, dict) else None
        for s in raw if isinstance(raw, list) else []:
            x = core.local_stream(s, minutes, episode, self.cfg.get("trackers", [])) if isinstance(s, dict) else None
            if x is None or rw.tainted(x):
                continue
            key = (x["infoHash"], x.get("fileIdx"))
            if key in seen:
                continue
            seen.add(key)
            out.append(x)
        return jresp({"streams": out})

    async def subtitles(self, rw, type_, id_, ext) -> web.Response:
        if not id_.startswith("tt"):
            return jresp({"subtitles": []})
        qid = quote(id_, safe=":")
        ours, os_ = await asyncio.gather(
            self.fetch("subtitle-ai", f"{self.gw}/subs/token/{self.tok_subs}/subtitles/{type_}/{qid}{ext}.json", self.t["subs"]),
            self.fetch("opensubtitles", f"{self.cfg['opensubtitlesUrl']}/subtitles/{type_}/{qid}{ext}.json", self.t["internet"], internet=True),
        )
        mine = []
        if isinstance(ours, dict) and isinstance(ours.get("subtitles"), list):
            mine = [x for x in (rw.subtitle(s) for s in ours["subtitles"] if isinstance(s, dict)) if x and str(x.get("url", "")).startswith(rw.base + "/")]
        public = []
        if isinstance(os_, dict) and isinstance(os_.get("subtitles"), list):
            own = {self.webtor_host.lower(), self.short.split("://", 1)[-1].split("/", 1)[0].lower()} | {h.lower() for h in self.cfg.get("ownHosts", [])}
            for s in os_["subtitles"]:
                u = s.get("url") if isinstance(s, dict) else None
                if isinstance(u, str) and u.startswith("https://") and u[8:].split("/", 1)[0].lower() not in own and not rw.tainted(s):
                    public.append(s)
        return jresp({"subtitles": core.merge_subtitles(mine, public), "cacheMaxAge": 0})

    async def subfile(self, s) -> web.StreamResponse:
        url = f"{self.gw}/subs/token/{self.tok_subs}/sub/{s.group('job')}.{s.group('v')}.srt"
        try:
            async with self.http.get(url, timeout=aiohttp.ClientTimeout(total=self.t["subfile"]), allow_redirects=False) as r:
                if r.status != 200:
                    log.warning("backend subtitle-ai file: HTTP %d", r.status)
                    return not_found()
                body = await r.read()
                h = dict(JSON_HEADERS)
                # under the person's code: never in a shared cache
                h["Cache-Control"] = "no-store" if r.headers.get("X-Subtitle-Partial") else "private, max-age=86400"
                if r.headers.get("X-Subtitle-Partial"):
                    h["X-Subtitle-Partial"] = "1"
                return web.Response(body=body, content_type="application/x-subrip", charset="utf-8", headers=h)
        except Exception as e:  # noqa: BLE001
            log.warning("backend subtitle-ai file: %s", type(e).__name__)
            return not_found()

    async def playlist(self, rw, p) -> web.Response:
        url = f"{self.gw}/dub/addon/{self.tok_dub}/hls/{p.group('job')}/dub-only/{p.group('name')}.m3u8"
        try:
            async with self.http.get(url, timeout=aiohttp.ClientTimeout(total=self.t["dub"]), allow_redirects=False) as r:
                if r.status != 200:
                    return web.Response(status=r.status if r.status in (404, 409) else 502, text="not playable yet\n", headers={"Cache-Control": "no-store"})
                text = await r.text()
        except Exception as e:  # noqa: BLE001
            log.warning("backend dubs playlist: %s", type(e).__name__)
            return web.Response(status=502, text="not playable yet\n", headers={"Cache-Control": "no-store"})
        out = rw.playlist(text)
        if out is None:
            log.error("dub playlist still names a token after rewriting: refused")
            return web.Response(status=502, text="not playable yet\n", headers={"Cache-Control": "no-store"})
        h = dict(JSON_HEADERS)
        h["Cache-Control"] = "no-store"
        return web.Response(text=out, content_type="application/vnd.apple.mpegurl", headers=h)

    async def play(self, account: str, nonce: str, base: str, jwt: str, waited: str = "") -> web.Response:
        """A torrent new to Webtor takes seconds to a minute. Nuvio's player
        drops a request without an answer after 15 s and takes a 404 as
        final, but follows redirects, each with a fresh 15 s: "not yet"
        sends it back here. After PLAY_WAITS it is a 404 (a 5xx would make
        the player start over six times), for GAVE_UP seconds at once: the
        phone app repeats a 404 too. The fetch goes on in Webtor."""
        if not core.JWT_RE.fullmatch(jwt):
            return not_found()

        start = time.monotonic()

        async def not_yet() -> web.Response:
            n = int(waited) if re.fullmatch(r"[0-9]", waited) else 0
            if n >= PLAY_WAITS:
                log.warning("backend webtor resolve: not ready after %d waits", n)
                self.gave_up[jwt] = time.time() + GAVE_UP
                return web.Response(status=404, text="not playable yet\n", headers={"Cache-Control": "no-store"})
            # an instant "not yet" must not use up the waits at once
            await asyncio.sleep(max(0, min(PLAY_HOLD, self.t["resolve"]) - (time.monotonic() - start)))
            return web.Response(status=302, headers={"Location": f"{base}/play/{jwt}?w={n + 1}", "Cache-Control": "no-store", "Referrer-Policy": "no-referrer"})

        now = time.time()
        hit = self.resolved.get(jwt)
        if hit and hit[0] > now:
            link = hit[1]
        elif not waited and self.gave_up.get(jwt, 0) > now:
            return web.Response(status=404, text="not playable yet\n", headers={"Cache-Control": "no-store"})
        else:
            try:
                link, status = await self.resolve(jwt)
            except TimeoutError:
                return await not_yet()
            except Exception as e:  # noqa: BLE001
                log.warning("backend webtor resolve: %s", type(e).__name__)
                return web.Response(status=502, text="not playable now\n", headers={"Cache-Control": "no-store"})
            if status == 503:
                return await not_yet()
            if link is None:
                log.warning("backend webtor resolve: HTTP %d, no file link", status)
                return web.Response(status=404 if status in (403, 404) else 502, text="not playable now\n", headers={"Cache-Control": "no-store"})
        d, name, query = link
        blob = core.seal(self.blob_key, account, nonce, f"{d}/{name}", query, self.cfg.get("fileTtl", 43200))
        return web.Response(
            status=302,
            headers={"Location": f"{base}/f/{blob}/{name}", "Cache-Control": "no-store", "Referrer-Policy": "no-referrer"},
        )

    async def resolve(self, jwt: str) -> tuple[tuple[str, str, str] | None, int]:
        """Webtor's file link of a play token, and its status."""
        link = None
        async with self.http.get(
            self.webtor_url(f"resolve/{jwt}"),
            timeout=aiohttp.ClientTimeout(total=self.t["resolve"]),
            allow_redirects=False,
        ) as r:
            if r.status in core.REDIRECT_STATUS:
                link = core.split_file_link(r.headers.get("Location", ""), self.webtor_host)
            if link:
                self.resolved[jwt] = (time.time() + 600, link)
            return link, r.status

    # --- the vault as folders for Kodi (kodi.py) ---------------------------

    async def kodi_request(self, request: web.Request, path: str) -> web.Response:
        h = {"Cache-Control": "no-store", "X-Content-Type-Options": "nosniff"}
        try:
            scheme, _, cred = request.headers.get("Authorization", "").partition(" ")
            code = base64.b64decode(cred, validate=True).decode().partition(":")[2] if scheme.lower() == "basic" else ""
        except ValueError:
            code = "?"
        who = self.lookup(code.lower()) if code else None
        if who is None:
            return web.Response(status=401, text="login needed\n", headers=h | {"WWW-Authenticate": 'Basic realm="Vault"'})
        self.state.touch(who[0])
        head = request.method == "HEAD"
        folder = path == "version" or path == "" or path.endswith("/")
        if folder:
            await self.kodi_fresh(60)
        if self.kodi.tree is None:
            # Kodi keeps its library when a source does not answer
            return web.Response(status=503, text="the vault does not answer\n", headers=h)
        if path == "version":
            return web.Response(text=self.kodi.version(), headers=h)
        segs = [unquote(x) for x in path.rstrip("/").split("/")] if path else []
        node = self.kodi.find(segs)
        if node is None or isinstance(node, str) != folder:
            return web.Response(status=404, text=NOT_FOUND, headers=h)
        if isinstance(node, str):
            return web.Response(text=node, content_type="text/html", charset="utf-8", headers=h)
        if "text" in node:
            return web.Response(text=node["text"], content_type="text/xml", charset="utf-8", headers=h)
        e = node["entry"]
        ctype = kodi.TYPES.get(e["ext"], "application/octet-stream")
        if head:
            # answered here: Kodi asks for every film at each clean-up, and
            # what reaches Webtor counts as watched
            return web.Response(headers=h | {"Content-Type": ctype, "Content-Length": str(e["size"]), "Accept-Ranges": "bytes"})
        return await self.kodi_play(segs, e, h)

    async def kodi_play(self, segs: list[str], e: dict, h: dict) -> web.Response:
        for attempt in (0, 1):
            hit = self.resolved.get(e["jwt"])
            link = hit[1] if hit and hit[0] > time.time() else None
            if link is None and e["jwt"]:
                try:
                    link, status = await self.resolve(e["jwt"])
                except Exception as x:  # noqa: BLE001
                    log.warning("backend webtor resolve: %s", type(x).__name__)
                    break
                if link is None:
                    log.warning("backend webtor resolve: HTTP %d, no file link", status)
            if link:
                up = f"{link[0]}/{link[1]}" + (f"?{link[2]}" if link[2] else "")
                return web.Response(headers=h | {"X-Accel-Redirect": "/.nuvio-kodi", "X-Nuvio-Upstream": up})
            if attempt == 0:
                # its token ran out (72 h): a new list has a new one
                await self.kodi_fresh(0, 30)
                node = self.kodi.find(segs)
                if not isinstance(node, dict) or "entry" not in node:
                    break
                e = node["entry"]
        return web.Response(status=502, text="not playable now\n", headers=h)

    async def kodi_fresh(self, age: float, wait: float = 10) -> None:
        """The list read again when older than `age`; an answer that takes
        longer than `wait` is for the next request."""
        if self.kodi_task is None and time.monotonic() - self.kodi_at >= age:
            self.kodi_task = asyncio.ensure_future(self.kodi_read())
        if self.kodi_task is not None:
            await asyncio.wait({self.kodi_task}, timeout=wait)

    async def kodi_read(self) -> None:
        try:
            self.kodi_at = time.monotonic()
            rw = core.Rewriter("", self.tok_webtor, self.tok_subs, self.tok_dub)

            def jwt_of(url):
                m = rw.play.fullmatch(url)
                return m.group(1) if m else None

            answer = await self.fetch("webtor", self.webtor_url("vault/files.json"), self.t["files"])
            bad = self.kodi.merge(answer, jwt_of, time.time())
            if bad is None:
                return
            if bad:
                log.warning("kodi: %d entries of the vault's list could not be read", bad)
            gate = asyncio.Semaphore(4)

            async def details(type_: str, id_: str) -> None:
                async with gate:
                    d = await self.fetch("cinemeta", f"{self.cfg['cinemetaUrl']}/meta/{type_}/{id_}.json", self.t["internet"], internet=True)
                if isinstance(d, dict) and isinstance(d.get("meta"), dict) and not rw.tainted(d["meta"]):
                    self.kodi.put_details(id_, d["meta"], time.time())

            await asyncio.gather(*(details(t, i) for t, i in self.kodi.wanted(time.time())))
            self.kodi.build(time.time())
            self.kodi.save()
        except Exception as e:  # noqa: BLE001
            log.error("kodi: the vault's list could not be taken (%s)", type(e).__name__)
        finally:
            self.kodi_task = None

    async def auth(self, request: web.Request) -> web.Response:
        """nginx's subrequest for f/ and d/<job>/<track>/ paths: 200 with
        the upstream path, or 403."""
        deny = web.Response(status=403, headers={"Cache-Control": "no-store"})
        uri = request.headers.get("X-Original-URI", "").split("?", 1)[0]
        m = ADDON_ROUTE.match(uri)
        if not m or not m.group("rest") or m.group("code") != m.group("code").lower():
            return deny
        who = self.lookup(m.group("code"))
        if who is None:
            return deny
        account, nonce = who
        rest = m.group("rest")
        f = FILE.fullmatch(rest)
        if f:
            d = core.unseal(self.blob_key, f.group("blob"))
            if not d or d.get("a") != account or d.get("n") != nonce or not self.state.active(account, nonce):
                return deny
            path = d.get("d", "")
            if not path.startswith("/torrent-http-proxy/") or path.rsplit("/", 1)[-1] != f.group("name"):
                return deny
            up = path + (f"?{d['q']}" if d.get("q") else "")
            self.state.touch(account)
            return web.Response(status=200, headers={"X-Nuvio-Upstream": up, "Cache-Control": "no-store"})
        s = SEGMENT.fullmatch(rest)
        if s:
            up = f"/dub/addon/{self.tok_dub}/hls/{s.group('job')}/dub-only/{s.group('track')}/{s.group('file')}"
            return web.Response(status=200, headers={"X-Nuvio-Upstream": up, "Cache-Control": "no-store"})
        return deny

    # --- the setup page ------------------------------------------------------

    def csrf(self, account: str) -> str:
        """Bound to the account's current nonce: a page from before a
        reset, revoke or restore can no longer post."""
        v = self.state.accounts.get(account) or {}
        return hmac.new(self.csrf_key, f"{account}\0{v.get('nonce', '')}".encode(), "sha256").hexdigest()

    def page_response(self, account: str, notice: str = "") -> web.Response:
        code = self.state.code_for(account)
        link = f"{self.short}/{code}" if code else None
        admin = self.state.listing() if account in self.cfg.get("admins", []) else None
        body = page.render(self.cfg.get("page", {}), account, link, self.csrf(account), admin, notice)
        return web.Response(text=body, content_type="text/html", headers=page.HEADERS)

    async def setup(self, request: web.Request) -> web.StreamResponse:
        account = request.headers.get("X-Nuvio-Account", "").strip().lower()
        if not core.ACCOUNT_RE.fullmatch(account):
            return web.Response(status=403, text="no account\n", headers={"Cache-Control": "no-store"})
        path = request.raw_path.split("?", 1)[0]
        if request.method in ("GET", "HEAD") and path == "/setup/":
            return self.page_response(account)
        if request.method != "POST" or path not in ("/setup/reset", "/setup/admin"):
            return not_found()
        origin = request.headers.get("Origin")
        if origin is not None and origin != f"https://{self.webtor_host}":
            return web.Response(status=403, text="wrong origin\n")
        if request.content_length is None or request.content_length > 2048:
            return web.Response(status=413, text="too large\n")
        form = parse_qs((await request.read()).decode("utf-8", "replace"))
        csrf = form.get("csrf", [""])[0]
        if not hmac.compare_digest(csrf, self.csrf(account)):
            return web.Response(status=403, text="stale page: reload it\n")
        if path == "/setup/reset":
            self.state.reset(account)
            log.info("account %s: reset its address", account)
        else:
            if account not in self.cfg.get("admins", []):
                return web.Response(status=403, text="admins only\n")
            target = form.get("account", [""])[0]
            action = form.get("action", [""])[0]
            if not core.ACCOUNT_RE.fullmatch(target) or action not in ("revoke", "restore"):
                return web.Response(status=400, text="bad request\n")
            getattr(self.state, action)(target)
            log.info("admin %s: %s %s", account, action, target)
        return web.Response(status=303, headers={"Location": "/setup/", "Cache-Control": "no-store"})


def listeners() -> dict[str, socket.socket]:
    if os.environ.get("LISTEN_PID") != str(os.getpid()):
        raise SystemExit("nuvio-addon: no sockets passed (run through nuvio-addon.socket / nuvio-addon-page.socket)")
    n = int(os.environ.get("LISTEN_FDS", "0"))
    names = os.environ.get("LISTEN_FDNAMES", "").split(":")
    return {names[i] if i < len(names) else str(i): socket.socket(fileno=3 + i) for i in range(n)}


async def serve(app_state: App) -> None:
    socks = listeners()
    runners = []
    for name, handler in (("addon", app_state.addon), ("page", app_state.setup)):
        if name not in socks:
            raise SystemExit(f"nuvio-addon: socket {name} missing")
        a = web.Application(client_max_size=4096)
        a.router.add_route("*", "/{tail:.*}", handler)
        if name == "addon":
            a.on_startup.append(app_state.start)
            a.on_cleanup.append(app_state.stop)
        runner = web.AppRunner(a, access_log=None)
        await runner.setup()
        await web.SockSite(runner, socks[name]).start()
        runners.append(runner)
    log.info("nuvio-addon: serving")
    stop = asyncio.Event()
    # systemd's stop: end cleanly, so the last-used times are written
    for sig in (signal.SIGTERM, signal.SIGINT):
        asyncio.get_running_loop().add_signal_handler(sig, stop.set)
    try:
        await stop.wait()
    finally:
        for r in runners:
            await r.cleanup()


def print_code(args) -> None:
    """Reads only: the running service owns the state file."""
    with open(args.config) as f:
        path = os.path.join(json.load(f)["stateDir"], "state.json")
    with open(path) as f:
        v = json.load(f)["accounts"].get(args.code)
    if not v or v.get("revoked"):
        raise SystemExit("nuvio-addon: no active address for this account")
    key = bytes.fromhex(read_secret(os.path.join(args.credentials, "key")))
    print(core.make_code(core.derive(key, "code"), args.code, v["nonce"]))


def main() -> None:
    p = argparse.ArgumentParser(description="One Stremio/Nuvio add-on per person")
    p.add_argument("--config", required=True)
    p.add_argument("--credentials", default=os.environ.get("CREDENTIALS_DIRECTORY", ""))
    p.add_argument("--code", metavar="ACCOUNT", help="print an account's code and end (root; tools/tv-kodi)")
    args = p.parse_args()
    if args.code:
        return print_code(args)
    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(name)s: %(message)s")
    with open(args.config) as f:
        cfg = json.load(f)
    app_state = App(cfg, args.credentials)
    asyncio.run(serve(app_state))


if __name__ == "__main__":
    main()
