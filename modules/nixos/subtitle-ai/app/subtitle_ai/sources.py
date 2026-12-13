"""English source subtitles from OpenSubtitles, anonymously:
  - rest.opensubtitles.org (the legacy REST search; by movie hash + size,
    then by IMDb id [+ season/episode]; download counts, gzip files),
  - opensubtitles-v3.strem.io (Stremio's OpenSubtitles add-on; fewer
    English files for older films, but a second index).
The pick: a hash match first (made for exactly this file, so in sync), then
the release name closest to the stream's filename, then downloads."""

from __future__ import annotations

import json
import logging
import re
import zlib
from dataclasses import dataclass
from urllib.parse import quote

import aiohttp

from . import srt

log = logging.getLogger("subtitle-ai.sources")

UA = "TemporaryUserAgent"
_TOKEN = re.compile(r"[a-z0-9]+")
_QUALITY = {
    "bluray", "brrip", "bdrip", "webrip", "web", "dl", "webdl", "hdtv", "dvdrip", "remux",
    "x264", "x265", "h264", "h265", "hevc", "2160p", "1080p", "720p", "480p", "amzn", "nf",
    "dsnp", "hmax", "atvp", "ma", "10bit", "hdr", "dv", "uhd", "proper", "repack", "extended",
    "remastered", "imax", "directors", "cut", "unrated",
}


DOWNLOAD_PREFIXES = ("https://dl.opensubtitles.org/", "https://subs5.strem.io/")


@dataclass
class Candidate:
    id: str
    url: str
    release: str
    downloads: int
    hash_match: bool
    encoding: str | None
    gz: bool
    origin: str
    hearing_impaired: bool = False


def parse_id(type_: str, id_: str) -> tuple[str, int | None, int | None] | None:
    """`tt0209144` / `tt0903747:1:2` -> (imdb digits, season, episode)."""
    m = re.fullmatch(r"tt(\d{5,10})(?::(\d{1,4}):(\d{1,5}))?", id_)
    if not m:
        return None
    if type_ == "series" and m.group(2) is None:
        return None
    s = int(m.group(2)) if m.group(2) else None
    e = int(m.group(3)) if m.group(3) else None
    return m.group(1), s, e


def similarity(a: str, b: str) -> float:
    """Release-name likeness (token Jaccard), group and source tokens
    weigh double: they decide the cut and frame timing."""
    ta, tb = set(_TOKEN.findall(a.lower())), set(_TOKEN.findall(b.lower()))
    if not ta or not tb:
        return 0.0
    inter = ta & tb
    w = sum(2 if t in _QUALITY or not t.isdigit() and len(t) > 2 else 1 for t in inter)
    return w / (len(ta | tb) + 1)


def pick(cands: list[Candidate], filename: str | None) -> list[Candidate]:
    def key(c: Candidate):
        sim = similarity(c.release, filename) if filename else 0.0
        return (c.hash_match, round(sim, 1), not c.hearing_impaired, c.downloads)

    return sorted(cands, key=key, reverse=True)


class OpenSubtitles:
    def __init__(
        self,
        session: aiohttp.ClientSession,
        rest_url: str,
        v3_url: str,
        download_prefixes: tuple[str, ...] = DOWNLOAD_PREFIXES,
    ):
        self.s = session
        self.rest = rest_url.rstrip("/")
        self.v3 = v3_url.rstrip("/")
        # the only places a subtitle file is fetched from (the search
        # answers name the links)
        self.prefixes = tuple(download_prefixes)

    async def _json(self, url: str):
        async with self.s.get(
            url, headers={"User-Agent": UA}, timeout=aiohttp.ClientTimeout(total=12), allow_redirects=False
        ) as r:
            if r.status != 200:
                raise RuntimeError(f"{r.status} from {url.split('?')[0][:80]}")
            buf = bytearray()
            async for chunk in r.content.iter_chunked(65536):
                buf += chunk
                if len(buf) > 4_000_000:
                    raise RuntimeError("search answer too large")
        return json.loads(bytes(buf))

    async def _rest_search(self, parts: dict) -> list[dict]:
        # the legacy API wants its path parameters in alphabetical order
        path = "/".join(f"{k}-{v}" for k, v in sorted(parts.items()))
        data = await self._json(f"{self.rest}/search/{path}")
        return data if isinstance(data, list) else []

    async def candidates(
        self,
        type_: str,
        id_: str,
        video_hash: str | None,
        video_size: int | None,
        filename: str | None,
    ) -> list[Candidate]:
        parsed = parse_id(type_, id_)
        if not parsed:
            return []
        imdb, season, episode = parsed
        out: dict[str, Candidate] = {}

        def add_rest(rows: list[dict], hashed: bool) -> None:
            for r in rows:
                if r.get("SubFormat", "srt").lower() != "srt" or r.get("SubLanguageID") != "eng":
                    continue
                if str(r.get("IDMovieImdb", "")).lstrip("0") != imdb.lstrip("0"):
                    continue
                if season is not None and (
                    str(r.get("SeriesSeason")) != str(season) or str(r.get("SeriesEpisode")) != str(episode)
                ):
                    continue
                if str(r.get("SubSumCD", "1")) != "1":
                    continue
                sid = "os" + str(r.get("IDSubtitleFile"))
                link = r.get("SubDownloadLink") or ""
                if not re.fullmatch(r"[0-9]{1,12}", sid[2:]) or not link.startswith(self.prefixes):
                    continue
                prev = out.get(sid)
                c = Candidate(
                    id=sid,
                    url=link,
                    release=r.get("MovieReleaseName") or r.get("SubFileName") or "",
                    downloads=int(r.get("SubDownloadsCnt") or 0),
                    hash_match=hashed or (prev.hash_match if prev else False),
                    encoding=r.get("SubEncoding") or None,
                    gz=True,
                    origin="rest",
                    hearing_impaired=str(r.get("SubHearingImpaired")) == "1",
                )
                out[sid] = c

        if video_hash and video_size and re.fullmatch(r"[0-9a-f]{16}", video_hash):
            try:
                add_rest(
                    await self._rest_search(
                        {"moviebytesize": video_size, "moviehash": video_hash, "sublanguageid": "eng"}
                    ),
                    True,
                )
            except Exception as e:
                log.info("hash search: %s", e)
        try:
            parts: dict = {"imdbid": imdb, "sublanguageid": "eng"}
            if season is not None:
                parts.update(season=season, episode=episode)
            add_rest(await self._rest_search(parts), False)
        except Exception as e:
            log.info("imdb search: %s", e)

        if len(out) < 3:
            extra = []
            if video_hash:
                extra.append(f"videoHash={quote(video_hash, safe='')}")
            if video_size:
                extra.append(f"videoSize={int(video_size)}")
            if filename:
                extra.append(f"filename={quote(filename, safe='')}")
            url = f"{self.v3}/subtitles/{type_}/{quote(id_, safe=':')}"
            url += ("/" + "&".join(extra) if extra else "") + ".json"
            try:
                data = await self._json(url)
                for r in data.get("subtitles") or []:
                    if r.get("lang") != "eng" or not str(r.get("url", "")).startswith(self.prefixes):
                        continue
                    sid = "v3" + str(r.get("id"))
                    if not re.fullmatch(r"[0-9]{1,12}", sid[2:]):
                        continue
                    out.setdefault(
                        sid,
                        Candidate(
                            id=sid,
                            url=r["url"],
                            release=r.get("movieReleaseName") or r.get("subtitleFileName") or "",
                            downloads=0,
                            hash_match=False,
                            encoding="utf-8",
                            gz=False,
                            origin="v3",
                        ),
                    )
            except Exception as e:
                log.info("v3 search: %s", e)
        return pick(list(out.values()), filename)

    async def download(self, c: Candidate, max_bytes: int = 2_000_000) -> list[srt.Cue]:
        if not c.url.startswith(self.prefixes):
            raise RuntimeError("download URL outside the allowed prefixes")
        async with self.s.get(
            c.url,
            headers={"User-Agent": UA},
            timeout=aiohttp.ClientTimeout(total=20),
            # the URL's prefix was checked; a redirect could leave it
            allow_redirects=False,
        ) as r:
            if r.status != 200:
                raise RuntimeError(f"download {r.status}")
            buf = bytearray()
            async for chunk in r.content.iter_chunked(65536):
                buf += chunk
                if len(buf) > max_bytes:
                    break
            raw = bytes(buf)
        if len(raw) > max_bytes:
            raise RuntimeError("subtitle file too large")
        if raw[:2] == b"\x1f\x8b":
            # bounded: a gzip bomb stops at 4 * max_bytes
            d = zlib.decompressobj(16 + zlib.MAX_WBITS)
            raw = d.decompress(raw, 4 * max_bytes)
        return srt.parse(srt.decode(raw, c.encoding))
