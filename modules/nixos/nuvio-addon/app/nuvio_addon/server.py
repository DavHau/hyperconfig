"""The add-on server (aiohttp), started by systemd with two sockets
(../../default.nix): `addon` (nginx's short host, tv.davhau.com: the
add-on, the per-person playback paths and nginx's auth subrequest) and
`page` (the gated /setup/ page on Webtor's site; nginx passes the
signed-in account as X-Nuvio-Account). Account headers are read on the
page socket only.

Add-on routes, all under /<code>/ (unknown and revoked codes: the same 404):
  manifest.json, catalog/<type>/<id>[/<extra>].json, meta/<type>/<id>.json,
  stream/<type>/<id>.json, subtitles/<type>/<id>[/<extra>].json
  play/<webtor JWT>        -> Webtor's /resolve, then 302 to f/<blob>/<name>
  d/<job>/<playlist>.m3u8  -> a dub playlist, its URLs per person
  sub/<job>.<tha|eng>.srt  -> subtitle-ai's file
  f/... and d/<job>/<track>/<segment>: nginx streams them after asking
  GET /auth (X-Original-URI), which answers the upstream path in
  X-Nuvio-Upstream.
WebDAV (/webdav/ on the short host, for TV players): nginx asks GET
/dav-auth with the client's Authorization header; a person's WebDAV
password (made on the setup page) answers 200 with Webtor's vault tree
path in X-Nuvio-Upstream (it holds the shared webdav token), else 401
(nginx adds the Basic challenge).

Backends through the nginx gateway on loopback (`gateway`): /webtor/
(Webtor's add-on), /subs/ (subtitle-ai), /dub/ (dubd); Cinemeta and
OpenSubtitles v3 on the internet. Each with its own timeout, all at once;
a backend that fails or is slow is left out of that answer and logged
(its name and the error class only: their URLs hold tokens)."""

from __future__ import annotations

import argparse
import asyncio
import hmac
import ipaddress
import json
import logging
import os
import re
import signal
import socket
import time
from urllib.parse import parse_qs, quote, unquote

import aiohttp
import aiohttp.abc
import aiohttp.resolver
from aiohttp import web

from . import core, page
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
PLAYLIST = re.compile(r"d/(?P<job>\d{1,9})/(?P<name>master|video|dub)\.m3u8")
SEGMENT = re.compile(r"d/(?P<job>\d{1,9})/(?P<track>video|dub)/(?P<file>[A-Za-z0-9._-]{1,128}\.(?:m4s|mp4))")
SUBFILE = re.compile(r"sub/(?P<job>[0-9a-f]{32})\.(?P<v>tha|eng)\.srt")
FILE = re.compile(r"f/(?P<blob>[A-Za-z0-9_-]{40,4096})/(?P<name>[^/]{1,1024})")


def read_secret(path: str) -> str:
    with open(path) as f:
        return f.read().strip()


def not_found() -> web.Response:
    return web.Response(status=404, text=NOT_FOUND, headers={"Cache-Control": "no-store"})


def jresp(obj, cache: str = "no-store") -> web.Response:
    h = dict(JSON_HEADERS)
    h["Cache-Control"] = cache
    return web.json_response(obj, headers=h)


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
        self.tok_dav = read_secret(os.path.join(cred, "webdav-token"))
        self.dav_key = core.derive(master, "dav")
        for name, t in (("webtor", self.tok_webtor), ("subs", self.tok_subs), ("dub", self.tok_dub), ("webdav", self.tok_dav)):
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
        self.cinemeta_catalogs: tuple[float, list | None] = (0.0, None)
        self.misses = 0
        self.dav_misses = 0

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
            await asyncio.sleep(60)
            try:
                self.state.flush()
            except OSError as e:
                log.error("state: cannot write (%s)", type(e).__name__)
            if self.misses:
                log.warning("%d requests with an unknown or revoked code in the last minute", self.misses)
                self.misses = 0
            if self.dav_misses:
                log.warning("%d WebDAV requests with wrong or no credentials in the last minute", self.dav_misses)
                self.dav_misses = 0
            now = time.time()
            self.resolved = {k: v for k, v in self.resolved.items() if v[0] > now}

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
        if raw == "/dav-auth":
            return self.dav_auth(request)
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
            name = self.cfg.get("addonName", "Dave's films")
            return jresp(core.manifest(name, await self.cinemeta_manifest_catalogs()), "private, max-age=600")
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
            return await self.play(account, nonce, base, rest[5:])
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

    async def streams(self, rw, type_, id_) -> web.Response:
        qid = quote(id_, safe=":")
        jobs = [self.fetch("webtor", self.webtor_url(f"stream/{type_}/{qid}.json"), self.t["webtor"])]
        if id_.startswith("tt"):
            jobs.append(self.fetch("dubs", f"{self.gw}/dub/addon/{self.tok_dub}/stream/{type_}/{qid}.json", self.t["dub"]))
        got = await asyncio.gather(*jobs)

        def items(d, fix):
            if not isinstance(d, dict) or not isinstance(d.get("streams"), list):
                return []
            # only entries we could rewrite onto the person's path: nothing
            # else of a backend (another URL, a bare infoHash) reaches the app
            return [x for x in (fix(s) for s in d["streams"] if isinstance(s, dict)) if x and str(x.get("url", "")).startswith(rw.base + "/")]

        webtor = items(got[0], rw.webtor_stream)
        dubs = items(got[1], rw.dub_stream) if len(got) > 1 else []
        return jresp({"streams": core.merge_streams(webtor, dubs)})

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

    async def play(self, account: str, nonce: str, base: str, jwt: str) -> web.Response:
        if not core.JWT_RE.fullmatch(jwt):
            return not_found()
        now = time.time()
        hit = self.resolved.get(jwt)
        if hit and hit[0] > now:
            link = hit[1]
        else:
            link = None
            try:
                async with self.http.get(
                    self.webtor_url(f"resolve/{jwt}"),
                    timeout=aiohttp.ClientTimeout(total=self.t["resolve"]),
                    allow_redirects=False,
                ) as r:
                    loc = r.headers.get("Location", "")
                    if r.status in (301, 302, 303, 307, 308):
                        link = core.split_file_link(loc, self.webtor_host)
                    status = r.status
            except Exception as e:  # noqa: BLE001
                log.warning("backend webtor resolve: %s", type(e).__name__)
                return web.Response(status=502, text="not playable now\n", headers={"Cache-Control": "no-store"})
            if link is None:
                log.warning("backend webtor resolve: HTTP %d, no file link", status)
                return web.Response(status=404 if status in (403, 404) else 502, text="not playable now\n", headers={"Cache-Control": "no-store"})
            self.resolved[jwt] = (now + 600, link)
        d, name, query = link
        blob = core.seal(self.blob_key, account, nonce, f"{d}/{name}", query, self.cfg.get("fileTtl", 43200))
        return web.Response(
            status=302,
            headers={"Location": f"{base}/f/{blob}/{name}", "Cache-Control": "no-store", "Referrer-Policy": "no-referrer"},
        )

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

    def dav_auth(self, request: web.Request) -> web.Response:
        """nginx's subrequest for /webdav/: 200 with Webtor's vault tree
        path, or 401."""
        h = {"Cache-Control": "no-store"}
        who = core.parse_basic(request.headers.get("Authorization", ""))
        if who and core.DAV_RE.fullmatch(who[1]) and self.state.dav_check(who[0], core.dav_hash(self.dav_key, who[0], who[1])):
            h["X-Nuvio-Upstream"] = f"/token/{self.tok_dav}/webdav/vault"
            return web.Response(status=200, headers=h)
        if request.headers.get("Authorization"):
            self.dav_misses += 1
        # nginx answers the client with its own 401 and Basic challenge
        return web.Response(status=401, headers=h)

    # --- the setup page ------------------------------------------------------

    def csrf(self, account: str) -> str:
        """Bound to the account's current nonce and WebDAV password time: a
        page from before a reset, revoke, restore or new WebDAV password
        can no longer post (a reload of "make a password" does not silently
        replace the one just shown)."""
        v = self.state.accounts.get(account) or {}
        return hmac.new(self.csrf_key, f"{account}\0{v.get('nonce', '')}\0{v.get('dav_created', '')}".encode(), "sha256").hexdigest()

    def page_response(self, account: str, notice: str = "", dav_password: str | None = None) -> web.Response:
        code = self.state.code_for(account)
        link = f"{self.short}/{code}" if code else None
        admin = self.state.listing() if account in self.cfg.get("admins", []) else None
        dav = {"url": f"{self.short}/webdav/", "on": self.state.dav_on(account), "password": dav_password} if link else None
        body = page.render(self.cfg.get("page", {}), account, link, self.csrf(account), admin, notice, dav)
        return web.Response(text=body, content_type="text/html", headers=page.HEADERS)

    async def setup(self, request: web.Request) -> web.StreamResponse:
        account = request.headers.get("X-Nuvio-Account", "").strip().lower()
        if not core.ACCOUNT_RE.fullmatch(account):
            return web.Response(status=403, text="no account\n", headers={"Cache-Control": "no-store"})
        path = request.raw_path.split("?", 1)[0]
        if request.method in ("GET", "HEAD") and path == "/setup/":
            return self.page_response(account)
        if request.method != "POST" or path not in ("/setup/reset", "/setup/admin", "/setup/dav"):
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
        elif path == "/setup/dav":
            action = form.get("action", [""])[0]
            if action == "off":
                self.state.dav_off(account)
                log.info("account %s: switched WebDAV off", account)
            elif action == "new":
                pw = core.new_dav_password()
                if not self.state.dav_set(account, core.dav_hash(self.dav_key, account, pw)):
                    return web.Response(status=403, text="switched off\n")
                log.info("account %s: made a new WebDAV password", account)
                # shown once, in this answer only (no redirect: the page
                # after it no longer knows the password)
                return self.page_response(account, "Your new WebDAV password is below. It is shown only now.", pw)
            else:
                return web.Response(status=400, text="bad request\n")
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


def main() -> None:
    p = argparse.ArgumentParser(description="One Stremio/Nuvio add-on per person")
    p.add_argument("--config", required=True)
    p.add_argument("--credentials", default=os.environ.get("CREDENTIALS_DIRECTORY", ""))
    args = p.parse_args()
    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(name)s: %(message)s")
    with open(args.config) as f:
        cfg = json.load(f)
    app_state = App(cfg, args.credentials)
    asyncio.run(serve(app_state))


if __name__ == "__main__":
    main()
