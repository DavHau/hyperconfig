"""Which Stremio video a dub belongs to, without asking anyone.

The add-on (dubd.addon_route) lists a job under its Stremio video id:
`tt<imdb>` for a film, `tt<imdb>:<season>:<episode>` for an episode, the
ids Stremio/Nuvio ask for (/stream/movie/tt...json,
/stream/series/tt...:S:E.json). dubd works it out when a job is created
(and for older jobs at start), in this order:

  1. Webtor's own metadata: the "Dub (AI)" button sends the IMDb id of the
     film (`video_id`) or of the series (`series_id`) that Webtor's
     enrichment matched to the torrent, the same ids its Stremio add-on
     uses; a series id gets the episode from the file name.
  2. bitmagnet: its content classification of the infohash (TMDB match
     with the IMDb id as an attribute, the episodes the torrent holds).
  3. The file/torrent name (guessit: title, year, SxxEyy) looked up in
     Cinemeta's search (the catalogue Stremio itself uses, IMDb ids),
     taking only an exact title match of the right type, by year when
     the name has one. A series is searched by the torrent's title (a
     pack's file names often carry the episode's title instead).

A wrong link is worse than none (the dub would play under another film
in Nuvio): extras (samples, trailers, featurettes) are never linked, and
the torrent-level sources (1, 2) count for a film only when the file's
own title is the torrent's.

Nothing found: the job still runs, the dashboard says "not linked to
Nuvio". The lookups are passed in (bitmagnet, cinemeta) so the tests
stub them.
"""
import re
import unicodedata

VIDEO_ID = re.compile(r"^tt\d{5,10}(:\d{1,4}:\d{1,4})?$")
IMDB = re.compile(r"^tt\d{5,10}$")


def parse_name(name):
    """A release name -> {title, year, season, episode} (None where absent)."""
    out = {"title": None, "year": None, "season": None, "episode": None, "extra": False}
    name = (name or "").strip().rsplit("/", 1)[-1]
    if not name:
        return out
    from guessit import guessit
    try:
        g = guessit(name)
    except Exception:   # guessit raises on odd input; a name is a hint only
        return out

    def first(v):
        return v[0] if isinstance(v, list) and v else v

    title = first(g.get("title"))
    out["title"] = str(title) if title else None
    for k in ("year", "season", "episode"):
        v = first(g.get(k))
        out[k] = v if isinstance(v, int) and not isinstance(v, bool) else None
    other = g.get("other") or []
    other = other if isinstance(other, list) else [other]
    words = " ".join(str(x) for x in [*other, g.get("alternative_title") or "", out["title"] or "", name])
    out["extra"] = bool(EXTRA.search(words))
    return out


EXTRA = re.compile(r"(?i)\b(sample|trailer|teaser|featurettes?|extras?|bonus|behind[ ._-]the[ ._-]scenes|"
                   r"deleted[ ._-]scenes?|making[ ._-]of|interviews?|bloopers?|gag[ ._-]reel)\b")


def norm(title):
    """Title for comparing: no accents, case, punctuation or leading article
    (letters of any script kept)."""
    t = unicodedata.normalize("NFKD", str(title or ""))
    t = "".join(c for c in t if not unicodedata.combining(c)).casefold()
    t = t.replace("&", " and ")
    t = re.sub(r"[\W_]+", " ", t).strip()
    return re.sub(r"^(the|a|an) ", "", t)


def display(title, year=None, season=None, episode=None):
    if not title:
        return None
    if season is not None and episode is not None:
        return f"{title} S{season}E{episode}"
    return f"{title} ({year})" if year else title


def _year_of(release_info):
    m = re.match(r"\s*(\d{4})", str(release_info or ""))
    return int(m.group(1)) if m else None


def pick_cinemeta(metas, title, year):
    """The search result that is this title: same normalised name, and the
    year (+-1: release vs festival dates) when the name gives one. Without
    a year only an unambiguous name counts."""
    want = norm(title)
    if not want:
        return None
    same = [m for m in metas if isinstance(m, dict) and IMDB.match(str(m.get("imdb_id") or m.get("id") or ""))
            and norm(m.get("name")) == want]
    if year:
        dated = [m for m in same if _year_of(m.get("releaseInfo")) is not None
                 and abs(_year_of(m.get("releaseInfo")) - year) <= 1]
        dated.sort(key=lambda m: abs(_year_of(m.get("releaseInfo")) - year))
        return dated[0] if dated else None
    return same[0] if len(same) == 1 else None


def _episode(f, t, extra=()):
    """(season, episode) of the file: its own name, else the torrent's name,
    else the one episode the torrent holds."""
    if f["season"] is not None and f["episode"] is not None:
        return f["season"], f["episode"]
    if f["episode"] is not None and t["season"] is not None:   # pack "S01/03 - Title.mkv"
        return t["season"], f["episode"]
    if t["season"] is not None and t["episode"] is not None:
        return t["season"], t["episode"]
    extra = list(extra)
    return extra[0] if len(extra) == 1 else (None, None)


def resolve(file_name="", torrent_name="", infohash="", hint_video=None, hint_series=None,
            bitmagnet=None, cinemeta=None, log=lambda m: None):
    """-> {video_id, display_title, source, note}; video_id None when unknown.

    bitmagnet(infohash) -> None or {kind: movie|series, imdb, title, year,
    episodes: [(s, e)], torrent_name}; cinemeta(kind, query) -> [metas].
    Either may raise (network): that source is skipped and logged."""
    f = parse_name(file_name)
    t = parse_name(torrent_name)
    season, episode = _episode(f, t)
    series = season is not None or f["episode"] is not None
    # a series by the torrent's title (pack files often carry the episode's)
    title = (t["title"] or f["title"]) if series else (f["title"] or t["title"])
    year = f["year"] or t["year"]
    res = {"video_id": None, "display_title": display(title, year, season, episode), "source": None, "note": None}
    if f["extra"]:
        return dict(res, note="an extra (sample, trailer, featurette), not the film")
    # the torrent-level film sources hold only for the torrent's own film
    whole = not (f["title"] and t["title"] and norm(f["title"]) != norm(t["title"]))

    # 1. Webtor's metadata (the button)
    if hint_video and VIDEO_ID.match(hint_video) and whole and f["episode"] is None:
        return dict(res, video_id=hint_video, source="webtor")
    if hint_series and IMDB.match(hint_series) and (whole or not f["title"]):
        if season is not None and episode is not None:
            return dict(res, video_id=f"{hint_series}:{season}:{episode}", source="webtor")
        res["note"] = "Webtor knows the series, the file name no episode"

    # 2. bitmagnet's classification of the torrent
    if bitmagnet and infohash:
        try:
            b = bitmagnet(infohash)
        except Exception as e:
            b = None
            log(f"link: bitmagnet lookup failed: {e}")
        if b:
            if not torrent_name and b.get("torrent_name"):
                t = parse_name(b["torrent_name"])
                season, episode = _episode(f, t)
                whole = not (f["title"] and t["title"] and norm(f["title"]) != norm(t["title"]))
                if series and t["title"] or not title:
                    title, year = t["title"] or title, t["year"] or year
            imdb = b.get("imdb") if IMDB.match(str(b.get("imdb") or "")) else None
            bt = b.get("title") or title
            if imdb and b.get("kind") == "movie" and f["episode"] is None and whole:
                return dict(res, video_id=imdb, source="bitmagnet", display_title=display(bt, b.get("year") or year))
            if imdb and b.get("kind") == "series":
                s, e = _episode(f, t, b.get("episodes") or ())
                if s is not None and e is not None:
                    return dict(res, video_id=f"{imdb}:{s}:{e}", source="bitmagnet", display_title=display(bt, None, s, e))
                res["note"] = "bitmagnet knows the series, not which episode this file is"
                res["display_title"] = display(bt)

    # 3. the name, looked up in Cinemeta
    if cinemeta and title and not series and not whole and not f["year"]:
        # one film of a collection, named without a year: too loose to look up
        res["note"] = res["note"] or f"{f['title']!r} is not the torrent's film and has no year"
    elif cinemeta and title:
        kind = "series" if series else "movie"
        try:
            metas = cinemeta(kind, title)
        except Exception as e:
            metas = []
            log(f"link: Cinemeta search failed: {e}")
        m = pick_cinemeta(metas or [], title, year)
        if m:
            imdb = str(m.get("imdb_id") or m.get("id"))
            name = m.get("name") or title
            if kind == "movie":
                return dict(res, video_id=imdb, source="cinemeta", display_title=display(name, _year_of(m.get("releaseInfo"))))
            if season is not None and episode is not None:
                return dict(res, video_id=f"{imdb}:{season}:{episode}", source="cinemeta",
                            display_title=display(name, None, season, episode))
            res["note"] = res["note"] or "series found, the file name names no episode"
            res["display_title"] = display(name)
        elif not res["note"]:
            res["note"] = f"no {kind} titled {title!r}" + (f" ({year})" if year else "") + " in Cinemeta"
    elif not res["note"]:
        res["note"] = "no title in the file name" if not title else "no lookup source configured"
    return res
