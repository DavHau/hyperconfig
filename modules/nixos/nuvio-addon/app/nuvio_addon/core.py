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
    """Webtor's list as it orders it (vault first, then the search
    results), then the AI dubs."""
    return list(webtor or []) + list(dubs or [])


# --- how a Webtor stream reads in the app -------------------------------------
#
# Nuvio (TV and phone) shows a stream as: its name in bold, then its
# description (or, without one, its title) below, the add-on's name next to
# it (TV) or as a group header (phone), and a size chip from
# behaviorHints.videoSize. It does not sort or filter plain add-on streams by
# quality; the user's own auto-play regex and badge rules read name, title and
# description (presets match "2160p|4k|remux", "hdr|dv|dolby vision").
# So: the name says where the stream comes from and Webtor's labels (Vault /
# the indexer's site, then 4K/1080p, DV, HDR, Remux: Discover's chips), one
# line; the description has the release name, then size, average bitrate and
# seeders.

# Discover's own spelling of resolutions (stream.js RESOLUTION_MAP)
_RESOLUTIONS = {"2160p": "4K", "4k": "4K", "uhd": "4K", "1440p": "2K"}
_BRACKET = re.compile(r"(?:⭐\s*)?\[([^\]\n]{0,16})\]")
_SIZE = re.compile(r"💾\s*(\d+(?:[.,]\d+)?)\s*(TB|GB|MB|KB)\b", re.I)
_SEEDERS = re.compile(r"👤\s*(\d{1,7})")
_UNITS = {"KB": 1024, "MB": 1024**2, "GB": 1024**3, "TB": 1024**4}
# a release naming one episode (S01E05), not a range or a season pack
_ONE_EPISODE = re.compile(r"(?i)(?<![a-z0-9])s\d{1,2}[ ._-]?e\d{1,4}(?![0-9])(?![ ._-]?(?:-|e\d))")
VAULT_LABEL = "Vault"
# names Webtor's vault rows had before its streams said just "Vault"
_VAULT_SOURCES = {"vault", "webtor vault"}
# Webtor's Library rows (the person's own library, pinned with ⭐)
_LIBRARY_SOURCES = {"webtor.io"}


def split_stream_name(name: str) -> tuple[str, list[str], str, bool]:
    """Webtor's stream name ("⭐ [⚡WT]\\nVault\\n2160p DV HDR Remux",
    "[WT]\\nbitmagnet\\n4k HDR") -> (source, labels, marker, starred).
    The marker is EnrichStream's: "⚡WT" (on the server already), "WT",
    "P2P", "RD", "TB", or "" without one. Labels split like Discover's
    parseStreamName (stream.js: on spaces and "|")."""
    lines = [x.strip() for x in str(name or "").split("\n") if x.strip()]
    marker, starred = "", False
    if lines:
        m = _BRACKET.fullmatch(lines[0])
        if m:
            marker, starred = m.group(1).strip(), lines[0].startswith("⭐")
            lines = lines[1:]
    source = lines[0] if lines else ""
    labels: list[str] = []
    for tok in re.split(r"[|\s]+", " ".join(lines[1:])):
        if not tok:
            continue
        tok = _RESOLUTIONS.get(tok.lower(), tok)
        if tok.lower() not in (x.lower() for x in labels):
            labels.append(tok)
    return source, labels, marker, starred


def runtime_minutes(runtime) -> float | None:
    """Cinemeta's runtime ("166 min", "2h 46min", "1h") in minutes."""
    if not isinstance(runtime, str):
        return None
    s = runtime.strip().lower()
    m = re.fullmatch(r"(?:(\d{1,2})\s*h(?:ours?|rs?)?)?\s*(?:(\d{1,4})\s*m(?:in(?:utes?|s)?)?)?", s)
    if not m or not (m.group(1) or m.group(2)):
        return None
    mins = int(m.group(1) or 0) * 60 + int(m.group(2) or 0)
    return float(mins) if mins > 0 else None


def stream_size(s: dict) -> int | None:
    """The stream's bytes: behaviorHints.videoSize, else the "💾 64.29 GB"
    in Webtor's title."""
    bh = s.get("behaviorHints")
    v = bh.get("videoSize") if isinstance(bh, dict) else None
    if isinstance(v, (int, float)) and not isinstance(v, bool) and v > 0:
        return int(v)
    for field in ("title", "description"):
        m = _SIZE.search(str(s.get(field) or ""))
        if m:
            return int(float(m.group(1).replace(",", ".")) * _UNITS[m.group(2).upper()])
    return None


def fmt_size(n: int) -> str:
    """Bytes as Nuvio's size chip writes them (1024-based, one decimal)."""
    for unit in ("TB", "GB", "MB"):
        v = n / _UNITS[unit]
        if v >= 1:
            return f"{v:.1f} {unit}" if v < 100 else f"{v:.0f} {unit}"
    return f"{n / 1024:.0f} KB"


def fmt_bitrate(bits_per_s: float) -> str:
    mb = bits_per_s / 1e6
    return f"{mb:.1f} Mbit/s" if mb < 10 else f"{mb:.0f} Mbit/s"


def average_bitrate(size: int | None, minutes: float | None) -> float | None:
    """size x 8 / runtime; None when either is unknown or the result is not
    a film's (a season pack's size over one episode's runtime)."""
    if not size or not minutes:
        return None
    b = size * 8 / (minutes * 60)
    return b if 0.1e6 <= b <= 400e6 else None


def present_stream(s: dict, minutes: float | None, episode: bool) -> dict:
    """One Webtor stream as Nuvio should show it (see the block above):
    name "Vault · 4K DV HDR Remux" / "⚡ bitmagnet · 4K HDR", description
    "<release>\\n💾 64.3 GB · ~55 Mbit/s · 👤 233", behaviorHints.videoSize.
    The bitrate is an estimate from Cinemeta's runtime (hence "~"), left out
    for an episode request unless the size is that one episode's file (a
    vault row) or the release names one episode."""
    source, labels, marker, starred = split_stream_name(s.get("name", ""))
    vault = source.lower() in _VAULT_SOURCES
    if vault:
        source = VAULT_LABEL
    elif source.lower() in _LIBRARY_SOURCES:
        source = "Library"
    head = f"{source} · {' '.join(labels)}" if labels else source
    # "Vault" says it all for the vault; elsewhere keep what the marker
    # tells: ⭐ the person's own library, ⚡ already on som, and a stream
    # som does not serve itself (P2P, a debrid service)
    if not vault:
        kind = marker.replace("⚡", "").strip()
        if kind and kind != "WT":
            head = f"{kind} · {head}"
        if "⚡" in marker:
            head = "⚡ " + head
        if starred:
            head = "⭐ " + head
    raw_title = str(s.get("title") or s.get("description") or "")
    release = raw_title.split("\n", 1)[0].strip()
    size = stream_size(s)
    facts = []
    if size:
        facts.append("💾 " + fmt_size(size))
        if not episode or vault or _ONE_EPISODE.search(release):
            br = average_bitrate(size, minutes)
            if br:
                facts.append("~" + fmt_bitrate(br))
    m = _SEEDERS.search(raw_title)
    if m and not vault:
        facts.append("👤 " + m.group(1))
    text = "\n".join(x for x in (release, " · ".join(facts)) if x)
    out = dict(s, name=head or s.get("name", ""))
    if text:
        out["title"] = text
        out["description"] = text
    if size:
        bh = dict(s["behaviorHints"]) if isinstance(s.get("behaviorHints"), dict) else {}
        bh["videoSize"] = size
        out["behaviorHints"] = bh
    return out


# --- the Local torrent add-on: the same releases for the TV's own engine ------
#
# Webtor's stream URL ends in a JWT (/stremio/resolve/<jwt>) whose payload
# names the torrent: {"hash": <infohash>, "idx": <file>} (vault rows, files
# Webtor knows) or {"hash", "s", "e"} (an indexer result: the file is picked
# at click time). Webtor itself resolved every indexer result to its
# infohash (Jackett's .torrent-only results included) and dropped the ones
# it could not, so reading the payload gives exactly Webtor's list. The
# payload is not verified here: it comes from our own backend, and an
# infohash is no secret.
#
# NuvioTV's engine (nuvio-engine file_selection.cpp) plays `fileIdx`, else
# the largest video file: never the requested episode. So an episode
# request keeps a torrent without a known file only when its release names
# that one episode (a season pack would play the wrong one). Its sources:
# only `tracker:` entries are used (on top of ~20 built-in ones); `dht:` is
# Stremio's spelling for "ask the DHT" and harmless there.

_HASH_RE = re.compile(r"[0-9a-f]{40}")
LOCAL_NAME = "Local torrent"
LOCAL_ID_SUFFIX = ".local"


def jwt_claims(jwt: str) -> dict | None:
    """The payload of a JWT (unverified), or None."""
    if not isinstance(jwt, str) or not JWT_RE.fullmatch(jwt):
        return None
    part = jwt.split(".")[1]
    try:
        d = json.loads(base64.urlsafe_b64decode(part + "=" * (-len(part) % 4)))
    except Exception:
        return None
    return d if isinstance(d, dict) else None


def torrent_of(url: str) -> tuple[str, int | None] | None:
    """Webtor's /stremio/resolve/<jwt> URL -> (infohash, file index or
    None), or None when it names no torrent."""
    if not isinstance(url, str):
        return None
    m = re.search(r"/stremio/resolve/(" + JWT_RE.pattern + r")$", url)
    c = jwt_claims(m.group(1)) if m else None
    if not c:
        return None
    h = str(c.get("hash") or "").lower()
    if not _HASH_RE.fullmatch(h):
        return None
    idx = c.get("idx")
    if not (isinstance(idx, int) and not isinstance(idx, bool) and 0 <= idx < 100000):
        idx = None
    return h, idx


def vault_hashes(streams, unnamed: set[str], named: bool) -> tuple[set[str], bool]:
    """The vault's torrents among Webtor's streams of a title: its Vault
    rows, its Library rows (one row per torrent, the Library's may stand for
    the vault's) and `unnamed`, vault torrents Webtor has no title for. And
    whether that is all: if the vault has the title (`named`) and no Vault
    row is there, its part of the list may have failed."""
    out, sure = set(), False
    for s in streams if isinstance(streams, list) else []:
        t = torrent_of(s.get("url", "")) if isinstance(s, dict) else None
        if not t:
            continue
        source = split_stream_name(s.get("name", ""))[0].lower()
        if t[0] in unnamed or source in _VAULT_SOURCES | _LIBRARY_SOURCES:
            out.add(t[0])
            sure = sure or source in _VAULT_SOURCES or not named and t[0] in unnamed
    return out, sure


def local_stream(raw: dict, minutes: float | None, episode: bool, trackers: list[str] | tuple[str, ...]) -> dict | None:
    """One of Webtor's streams (as its backend answered, before rewriting)
    as an infoHash stream for Nuvio's own engine, or None (no torrent, or
    an episode whose file is unknown inside a pack). Name \"Local torrent ·
    4K HDR Remux\", description: release, then where it was found, size,
    bitrate and seeders, from the same code as the Webtor rows."""
    t = torrent_of(raw.get("url", ""))
    if t is None:
        return None
    ih, idx = t
    shown = present_stream(raw, minutes, episode)
    source, labels, _marker, _starred = split_stream_name(raw.get("name", ""))
    if source.lower() in _VAULT_SOURCES:
        source = VAULT_LABEL
    elif source.lower() in _LIBRARY_SOURCES:
        source = "Library"
    lines = str(shown.get("description") or "").split("\n")
    release = lines[0] if lines else ""
    if idx is None and episode and not _ONE_EPISODE.search(release):
        return None
    facts = [x for x in [source] + (lines[1].split(" · ") if len(lines) > 1 else []) if x]
    desc = "\n".join(x for x in (release, " · ".join(facts)) if x)
    out = {
        "name": f"{LOCAL_NAME} · {' '.join(labels)}" if labels else LOCAL_NAME,
        "title": desc,
        "description": desc,
        "infoHash": ih,
        "sources": [f"tracker:{u}" for u in trackers if isinstance(u, str) and u] + [f"dht:{ih}"],
        "behaviorHints": {"bingeGroup": "nuvio-local|" + (" ".join(labels) or "other")},
    }
    if idx is not None:
        out["fileIdx"] = idx
    size = (shown.get("behaviorHints") or {}).get("videoSize")
    if size:
        out["behaviorHints"]["videoSize"] = size
    return out


def local_manifest(base_id: str = "com.davhau.nuvio") -> dict:
    """Streams only: catalogs, details and subtitles stay in the Webtor
    add-on (the subtitle resource answers an empty list: the request says
    that a player was opened, server.py's `opened`). Its own id and name, so Nuvio lists it as its own group (it
    groups streams by add-on name and keys add-ons by their base URL)."""
    return {
        "id": base_id + LOCAL_ID_SUFFIX,
        "version": "1.0.0",
        "name": LOCAL_NAME,
        "description": "The same torrents as the Webtor add-on, but your TV downloads them itself, from your own internet connection and without a VPN (Nuvio's P2P streams). Use it when the server is slow; the Webtor add-on streams through Dave's server.",
        "types": ["movie", "series"],
        "idPrefixes": ["tt", "wtv:"],
        "catalogs": [],
        "resources": [{"name": n, "types": ["movie", "series"], "idPrefixes": ["tt", "wtv:"]} for n in ("stream", "subtitles")],
        "behaviorHints": {"configurable": False, "configurationRequired": False, "p2p": True},
    }


def etag(body: bytes) -> str:
    return '"' + hashlib.sha256(body).hexdigest()[:32] + '"'


def etag_matches(if_none_match: str | None, tag: str) -> bool:
    if not if_none_match:
        return False
    if if_none_match.strip() == "*":
        return True
    for t in if_none_match.split(","):
        t = t.strip()
        if t.startswith("W/"):
            t = t[2:]
        if t == tag:
            return True
    return False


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
# the vault rows: plainly "Vault" (Dave: the add-on's name must not read as
# the vault, it carries search results too)
VAULT_NAME = "Vault"
DEFAULT_NAME = "Webtor"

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
        "description": "Everything from Dave's server: his Vault (films kept on the server, they start fastest) and torrent search through Webtor, Thai AI and OpenSubtitles subtitles, AI dubs, and Cinemeta's catalogue. One add-on per person.",
        "types": ["movie", "series"],
        "idPrefixes": ids,
        "catalogs": catalogs,
        "resources": [
            {"name": "catalog", "types": ["movie", "series"]},
            {"name": "meta", "types": ["movie", "series"], "idPrefixes": ids},
            {"name": "stream", "types": ["movie", "series"], "idPrefixes": ids},
            # wtv: no subtitles, but the request tells of a playback
            {"name": "subtitles", "types": ["movie", "series"], "idPrefixes": ["tt", "wtv:"]},
        ],
        "behaviorHints": {"configurable": False, "configurationRequired": False},
    }
