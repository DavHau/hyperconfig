"""The pure parts of the add-on (no I/O; ../tests/test_unit.py):

  - per-person codes: 12 characters from a 31-letter alphabet without
    look-alikes (no i, l, o, 0, 1), derived as HMAC(key, account, nonce),
    so the state file holds no code and a reset (new nonce) gives a new one;
  - file blobs: the internal Webtor file link (its path carries Webtor's
    own api-key and a signed token, usable at webtor's public
    /torrent-http-proxy/ by anyone) sealed with AES-GCM together with the
    account and its nonce, so a player gets only /<code>/f/<blob>/<name>
    and a revoked person's blobs stop at the next request;
  - rewriting the URLs our backends answer (they carry the backends'
    shared tokens) into per-person paths under the short host, and
    dropping anything that still carries a shared token;
  - merging and ordering the backends' answers; request validation.
"""

from __future__ import annotations

import base64
import hashlib
import hmac
import json
import os
import re
import time

from cryptography.hazmat.primitives.ciphers.aead import AESGCM

ALPHABET = "abcdefghjkmnpqrstuvwxyz23456789"
CODE_LEN = 12
CODE_RE = re.compile(f"[{ALPHABET}]{{{CODE_LEN}}}")
ACCOUNT_RE = re.compile(r"[a-z0-9][a-z0-9._-]{0,63}")

TYPE_RE = re.compile(r"movie|series")
# Stremio ids we route: IMDb (episodes tt..:S:E), Webtor's vault ids
# (wtv:<infohash>[:S:E]) and library ids (wt-...)
ID_RE = re.compile(
    r"tt\d{1,10}(?::\d{1,4}:\d{1,5})?"
    r"|wtv:[0-9a-f]{40}(?::\d{1,4}:\d{1,5})?"
    r"|wt-[A-Za-z0-9-]{1,64}(?::\d{1,4}:\d{1,5})?"
)
# the extra path segment (search=..&skip=.., videoHash=..&filename=..):
# one segment, still percent-encoded; never an encoded slash/backslash
EXTRA_RE = re.compile(r"[A-Za-z0-9%=&._~+!*'(),:@-]{1,1024}")
JWT_RE = re.compile(r"[A-Za-z0-9_-]{1,1200}\.[A-Za-z0-9_-]{1,2400}\.[A-Za-z0-9_-]{1,200}")
BLOB_RE = re.compile(r"[A-Za-z0-9_-]{40,4096}")


def derive(master: bytes, label: str) -> bytes:
    return hmac.new(master, b"nuvio-addon/" + label.encode(), hashlib.sha256).digest()


# --- WebDAV passwords --------------------------------------------------------
# A person's WebDAV login for TV players (Kodi, VLC, Nova): user = the
# pocket-id account, password = 20 random characters of ALPHABET (~99 bits),
# made here and shown once. The state keeps only HMAC(dav key, account,
# password): with that much entropy a keyed hash is as good as a slow one,
# and the check stays cheap under a guessing flood.

DAV_LEN = 20
DAV_RE = re.compile(f"[{ALPHABET}]{{{DAV_LEN}}}")


def new_dav_password() -> str:
    return "".join(ALPHABET[b % len(ALPHABET)] for b in _unbiased(DAV_LEN))


def _unbiased(n: int) -> list[int]:
    out: list[int] = []
    lim = 256 - 256 % len(ALPHABET)
    while len(out) < n:
        for b in os.urandom(n * 2):
            if b < lim and len(out) < n:
                out.append(b)
    return out


def dav_hash(dav_key: bytes, account: str, password: str) -> str:
    return hmac.new(dav_key, f"{account}\0{password}".encode(), hashlib.sha256).hexdigest()


def parse_basic(header: str) -> tuple[str, str] | None:
    """(account, password) of an `Authorization: Basic` header, account
    lower-cased; None for anything malformed."""
    scheme, _, b64 = header.strip().partition(" ")
    if scheme.lower() != "basic" or not b64 or len(b64) > 512:
        return None
    try:
        raw = base64.b64decode(b64.strip(), validate=True).decode("utf-8")
    except Exception:
        return None
    user, sep, pw = raw.partition(":")
    if not sep:
        return None
    user = user.strip().lower()
    if not ACCOUNT_RE.fullmatch(user):
        return None
    return user, pw


def make_code(code_key: bytes, account: str, nonce: str) -> str:
    d = hmac.new(code_key, f"{account}\0{nonce}".encode(), hashlib.sha256).digest()
    n = int.from_bytes(d, "big")
    out = []
    for _ in range(CODE_LEN):
        n, r = divmod(n, len(ALPHABET))
        out.append(ALPHABET[r])
    return "".join(out)


def valid_extra(extra: str) -> bool:
    if not EXTRA_RE.fullmatch(extra):
        return False
    low = extra.lower()
    return "%2f" not in low and "%5c" not in low and "%00" not in low


def valid_id(i: str) -> bool:
    return bool(ID_RE.fullmatch(i))


# --- sealed file links ---------------------------------------------------


def seal(blob_key: bytes, account: str, nonce: str, upstream_dir: str, query: str, ttl: int, now: float | None = None) -> str:
    now = time.time() if now is None else now
    body = json.dumps({"a": account, "n": nonce, "d": upstream_dir, "q": query, "e": int(now + ttl)}, separators=(",", ":")).encode()
    iv = os.urandom(12)
    ct = AESGCM(blob_key).encrypt(iv, body, b"nuvio-file")
    return base64.urlsafe_b64encode(iv + ct).rstrip(b"=").decode()


def unseal(blob_key: bytes, blob: str, now: float | None = None) -> dict | None:
    """The sealed fields, or None when forged, damaged or expired."""
    if not BLOB_RE.fullmatch(blob):
        return None
    try:
        raw = base64.urlsafe_b64decode(blob + "=" * (-len(blob) % 4))
        body = AESGCM(blob_key).decrypt(raw[:12], raw[12:], b"nuvio-file")
        d = json.loads(body)
    except Exception:
        return None
    now = time.time() if now is None else now
    if not isinstance(d, dict) or d.get("e", 0) < now:
        return None
    return d


def split_file_link(location: str, webtor_host: str) -> tuple[str, str, str] | None:
    """Webtor's /resolve answer (a /torrent-http-proxy/ link, absolute on
    its public host or relative) -> (directory, file name, query); None for
    anything else (a paywall clip, another host)."""
    m = re.fullmatch(r"(?:https?://([^/?#]+))?(/torrent-http-proxy/[^?#]+)(?:\?([^#]*))?", location)
    if not m:
        return None
    host, path, query = m.group(1), m.group(2), m.group(3) or ""
    if host is not None and host.lower() != webtor_host.lower():
        return None
    if "/../" in path or "/./" in path or path.endswith("/..") or "//" in path[1:]:
        return None
    # torrent file names are anyone's content: no encoded dot, slash,
    # backslash or NUL either (the path is passed upstream as it is)
    low = path.lower()
    if any(x in low for x in ("%2e", "%2f", "%5c", "%00")):
        return None
    d, _, name = path.rpartition("/")
    if not name or not d.startswith("/torrent-http-proxy"):
        return None
    return d, name, query


# --- redirects of the internet add-ons ---------------------------------------

REDIRECT_STATUS = (301, 302, 303, 307, 308)
MAX_REDIRECTS = 3
_HOST_RE = re.compile(r"[a-z0-9](?:[a-z0-9-]{0,62}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,62}[a-z0-9])?)+")
_PATH_RE = re.compile(r"/[A-Za-z0-9%=&._~+!*'(),:@/-]{0,2048}")
_QUERY_RE = re.compile(r"[A-Za-z0-9%=&._~+!*'(),:@/-]{0,2048}")


def _origin(url: str) -> str | None:
    m = re.fullmatch(r"(https?://[^/?#]+)(?:[/?#].*)?", url)
    return m.group(1).lower() if m else None


def redirect_target(location: str, current: str, domains: list[str] | tuple[str, ...]) -> tuple[str, bool] | None:
    """A redirect of Cinemeta or OpenSubtitles (Cinemeta's catalogs answer
    307 to cinemeta-catalogs.strem.io) -> (URL to follow, same origin), or
    None when it must not be followed:
      - on the origin of `current` (relative, or the same scheme, host and
        port): as trusted as the configured base itself;
      - else only an absolute https URL on the default port to a host name
        under one of `domains` (never an IP literal, credentials, a port
        or odd characters), rebuilt from its checked parts so that aiohttp
        connects to the host we checked. The address that name resolves to
        is checked as well (server.PublicResolver: public addresses only),
        so no redirect reaches loopback or the LAN."""
    if not isinstance(location, str) or not location or len(location) > 4096:
        return None
    origin = _origin(current)
    if location.startswith("/") and not location.startswith("//"):
        location = f"{origin}{location}" if origin else location
    m = re.fullmatch(r"(https?)://([^/?#]+)(/[^?#]*)?(?:\?([^#]*))?(?:#.*)?", location, re.I)
    if not m:
        return None
    scheme, host, path, query = m.group(1).lower(), m.group(2).lower(), m.group(3) or "/", m.group(4)
    if not _PATH_RE.fullmatch(path) or "/../" in path + "/" or "/./" in path + "/":
        return None
    if query is not None and not _QUERY_RE.fullmatch(query):
        return None
    tail = path + (f"?{query}" if query else "")
    if origin is not None and f"{scheme}://{host}" == origin:
        return f"{origin}{tail}", True
    if scheme != "https":
        return None
    if host.endswith(":443"):
        host = host[:-4]
    if not _HOST_RE.fullmatch(host) or host.rsplit(".", 1)[-1].isdigit():
        return None
    if not any(host == d or host.endswith("." + d) for d in (x.lower().strip(".") for x in domains) if d):
        return None
    return f"https://{host}{tail}", False


# --- rewriting -------------------------------------------------------------


class Rewriter:
    """Per request: the person's base (https://<short host>/<code>) and the
    backends' shared tokens."""

    def __init__(self, base: str, webtor_token: str, subs_token: str, dub_token: str):
        self.base = base.rstrip("/")
        self.secrets = [t for t in (webtor_token, subs_token, dub_token) if t]
        # Webtor's raw file links carry its own api-key and file token:
        # never passed on, whatever field they turn up in
        self.markers = ("torrent-http-proxy", "api-key=")
        self.play = re.compile(
            r"https?://[^/\s\"]+/token/" + re.escape(webtor_token) + r"/stremio/resolve/(" + JWT_RE.pattern + r")"
        )
        self.dub = re.compile(r"https?://[^/\s\"]+/dub/addon/" + re.escape(dub_token) + r"/hls/(\d{1,9})/dub-only/")
        self.sub = re.compile(
            r"https?://[^/\s\"]+/token/" + re.escape(subs_token) + r"/sub/([0-9a-f]{32})\.(tha|eng)\.srt"
        )

    def tainted(self, obj) -> bool:
        s = obj if isinstance(obj, str) else json.dumps(obj)
        low = s.lower()
        return any(t in s for t in self.secrets) or any(m in low for m in self.markers)

    def webtor_stream(self, s: dict) -> dict | None:
        url = s.get("url")
        if isinstance(url, str):
            m = self.play.fullmatch(url)
            if m:
                s = dict(s, url=f"{self.base}/play/{m.group(1)}")
        return None if self.tainted(s) else s

    def dub_stream(self, s: dict) -> dict | None:
        url = s.get("url")
        if isinstance(url, str):
            m = re.fullmatch(self.dub.pattern + r"master\.m3u8", url)
            if m:
                s = dict(s, url=f"{self.base}/d/{m.group(1)}/master.m3u8")
        return None if self.tainted(s) else s

    def subtitle(self, s: dict) -> dict | None:
        url = s.get("url")
        if isinstance(url, str):
            m = self.sub.fullmatch(url)
            if m:
                s = dict(s, url=f"{self.base}/sub/{m.group(1)}.{m.group(2)}.srt")
        return None if self.tainted(s) else s

    def playlist(self, text: str) -> str | None:
        """A dub HLS playlist: its absolute URLs onto the person's path."""
        out = self.dub.sub(lambda m: f"{self.base}/d/{m.group(1)}/", text)
        return None if self.tainted(out) else out

    def clean(self, items: list) -> list:
        return [i for i in items if isinstance(i, dict) and not self.tainted(i)]


# --- merging ---------------------------------------------------------------


def merge_streams(webtor: list | None, dubs: list | None) -> list:
    """Webtor's list as it orders it (vault first, then [WT] results),
    then the AI dubs."""
    return list(webtor or []) + list(dubs or [])


def _is_lang(s: dict, *codes: str) -> bool:
    return str(s.get("lang", "")).lower() in codes


def merge_subtitles(ours: list | None, opensubs: list | None) -> list:
    """Thai (ours: the AI one, then OpenSubtitles' human ones), then
    English (ours, then OpenSubtitles'), then the rest in OpenSubtitles'
    order; no duplicate urls."""
    ours, opensubs = list(ours or []), list(opensubs or [])
    first = [s for s in ours if _is_lang(s, "tha", "th")] + [s for s in opensubs if _is_lang(s, "tha", "th")]
    eng = [s for s in ours if _is_lang(s, "eng", "en")] + [s for s in opensubs if _is_lang(s, "eng", "en")]
    rest = [s for s in ours if s not in first and s not in eng] + [s for s in opensubs if not _is_lang(s, "eng", "en", "tha", "th")]
    seen, out = set(), []
    for s in first + eng + rest:
        u = s.get("url")
        if u in seen:
            continue
        seen.add(u)
        out.append(s)
    return out


CINEMETA_CATALOGS = ("top", "year", "imdbRating")
CINEMETA_PREFIX = "cinemeta."
VAULT_ID = "webtor-vault"
VAULT_NAME = "Webtor vault"

# Cinemeta's catalogs as its manifest names them, for when it cannot be
# asked (the manifest must still list rows and search)
CINEMETA_FALLBACK = [
    {"type": t, "id": "top", "name": "Popular", "extra": [{"name": "search"}, {"name": "skip"}]} for t in ("movie", "series")
]


def manifest(name: str, cinemeta_catalogs: list | None) -> dict:
    cm = [c for c in (cinemeta_catalogs or []) if isinstance(c, dict) and c.get("id") in CINEMETA_CATALOGS and c.get("type") in ("movie", "series")]
    if not cm:
        cm = CINEMETA_FALLBACK
    catalogs = [
        {"type": "movie", "id": VAULT_ID, "name": VAULT_NAME},
        {"type": "series", "id": VAULT_ID, "name": VAULT_NAME},
    ]
    for c in cm:
        e = {k: c[k] for k in ("type", "name", "extra", "extraSupported", "extraRequired", "genres") if k in c}
        e["id"] = CINEMETA_PREFIX + c["id"]
        e.setdefault("name", c["id"])
        catalogs.append(e)
    ids = ["tt", "wtv:", "wt-"]
    return {
        "id": "com.davhau.nuvio",
        "version": "1.0.0",
        "name": name,
        "description": "Films and series from Dave's Webtor (vault and search), Thai AI and OpenSubtitles subtitles, AI dubs, and Cinemeta's catalogue: one add-on per person.",
        "types": ["movie", "series"],
        "idPrefixes": ids,
        "catalogs": catalogs,
        "resources": [
            {"name": "catalog", "types": ["movie", "series"]},
            {"name": "meta", "types": ["movie", "series"], "idPrefixes": ids},
            {"name": "stream", "types": ["movie", "series"], "idPrefixes": ids},
            {"name": "subtitles", "types": ["movie", "series"], "idPrefixes": ["tt"]},
        ],
        "behaviorHints": {"configurable": False, "configurationRequired": False},
    }
