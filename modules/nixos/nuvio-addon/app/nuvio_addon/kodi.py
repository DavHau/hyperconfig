"""The vault as folders for Kodi's library: https://<short host>/kodi/, read
only, HTTP Basic with any user name and the person's own code as password.

  movies/<Name> (<year>) [<n>-<idx>].mkv + .nfo
  shows/<Name> (<year>) [<id>]/tvshow.nfo, S01E02 <Name> [<n>-<idx>].mkv + .nfo

Kodi's own rules decide the shape (checked in Kodi 21's source):
  - films lie flat in one folder: Kodi never cleans a film whose whole folder
    is gone;
  - a folder's date has to move when its content does, else the episodes of a
    show already known are not read again;
  - a name must not change: to Kodi a renamed file is a new film, unwatched.
    So names are kept per title, and a torrent once identified keeps its
    title. Only one that nothing had identified moves to its real title;
  - an .nfo is read once: a title is listed when its details are there, or
    when they have not come for DETAILS_WAIT;
  - HEAD and lists are answered here, never by Webtor: Kodi asks for every
    file at each clean-up, and the vault's cleaner takes what reaches Webtor
    for watching. Only a GET of a film does (nginx streams it).

The pure part (tests/test_kodi.py); server.py does the requests."""

from __future__ import annotations

import hashlib
import html
import json
import os
import re
import time
from urllib.parse import quote
from xml.sax.saxutils import escape

DETAILS_WAIT = 3600
FIRST_WAIT = 600
DETAILS_AGE = 7 * 86400
HASH_RE = re.compile(r"[0-9a-f]{40}")
EXT_RE = re.compile(r"\.[A-Za-z0-9]{1,5}$")
TYPES = {".mkv": "video/x-matroska", ".mp4": "video/mp4", ".m4v": "video/mp4", ".webm": "video/webm", ".avi": "video/x-msvideo", ".ts": "video/mp2t"}
MONTHS = "Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec".split()


def clean_name(s: str) -> str:
    """One path segment: no separators, controls or leading dots."""
    s = re.sub(r"[\x00-\x1f\x7f/\\:*?\"<>|%]+", " ", str(s or ""))
    return re.sub(r"\s+", " ", s).strip(" .")[:120].strip(" .") or "Unknown"


def plain(s) -> str:
    """Without what XML and UTF-8 cannot carry."""
    return re.sub(r"[\x00-\x08\x0b\x0c\x0e-\x1f\ufffe\uffff\ud800-\udfff]", "", str(s))


def xml(s) -> str:
    return escape(plain(s))


def year_of(s) -> str:
    m = re.search(r"\d{4}", str(s or ""))
    return m.group(0) if m else ""


def https(u) -> str:
    return u if isinstance(u, str) and re.fullmatch(r"https://[^\s\"<>]{1,1000}", u) else ""


def listing(items: list[tuple[str, int | None, int]]) -> str:
    """nginx's autoindex, which Kodi reads: (name, size or None for a folder,
    time)."""
    out = ["<html><head><title>Vault</title></head><body><pre>"]
    for name, size, when in sorted(items):
        t = time.gmtime(when)
        tail = "/" if size is None else ""
        date = f"{t.tm_mday:02d}-{MONTHS[t.tm_mon - 1]}-{t.tm_year} {t.tm_hour:02d}:{t.tm_min:02d}"
        out.append(f'<a href="{quote(name, safe="")}{tail}">{html.escape(name)}{tail}</a> {date} {"-" if size is None else size}')
    return "\n".join(out) + "\n</pre></body></html>\n"


def details_of(meta: dict) -> dict:
    """What an .nfo needs of Cinemeta's meta."""

    def texts(v) -> list[str]:
        return [x for x in v if isinstance(x, str)][:12] if isinstance(v, list) else []

    d = {k: str(meta.get(k) or "")[:4000] for k in ("description", "runtime", "released", "imdbRating")}
    d["poster"], d["background"] = https(meta.get("poster")), https(meta.get("background"))
    d["genres"] = texts(meta.get("genres") or meta.get("genre"))
    d["cast"], d["director"] = texts(meta.get("cast")), texts(meta.get("director"))
    eps = {}
    for v in meta.get("videos") if isinstance(meta.get("videos"), list) else []:
        if not isinstance(v, dict):
            continue
        s, e = v.get("season"), v.get("episode") or v.get("number")
        if isinstance(s, int) and isinstance(e, int):
            eps[f"{s}:{e}"] = {
                "title": str(v.get("name") or v.get("title") or "")[:300],
                "plot": str(v.get("overview") or v.get("description") or "")[:2000],
                "aired": str(v.get("released") or v.get("firstAired") or "")[:10],
                "thumb": https(v.get("thumbnail")),
            }
    d["episodes"] = eps
    return d


class Library:
    """What is listed, kept in `path` so that names and dates outlive a
    restart and a Webtor that does not answer."""

    def __init__(self, path: str):
        self.path = path
        self.files: dict[str, dict] | None = None  # None: Webtor never answered
        self.names: dict[str, list[str]] = {}
        self.details: dict[str, dict] = {}
        self.waiting: dict[str, float] = {}
        self.dates: dict[str, list] = {}
        self.unsure: dict[str, float] = {}
        self.since = 0.0
        self.tree: dict[str, dict] | None = None  # None: nothing to show yet
        try:
            with open(path) as f:
                d = json.load(f)
            self.files, self.names, self.details = d["files"], d["names"], d["details"]
            self.waiting, self.dates = d["waiting"], d["dates"]
            self.build(time.time())
        except Exception:  # noqa: BLE001 - missing or damaged: begin anew
            self.files, self.names, self.details, self.waiting, self.dates = None, {}, {}, {}, {}
            self.tree = None

    def save(self) -> None:
        tmp = self.path + ".tmp"
        with open(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
            d = {k: getattr(self, k) for k in ("names", "details", "waiting", "dates")}
            # without the play tokens: the next list has new ones
            json.dump(d | {"files": {k: e | {"jwt": ""} for k, e in self.files.items()}}, f)
        os.replace(tmp, self.path)

    # --- Webtor's answer

    def merge(self, answer, jwt_of, now: float) -> int | None:
        """Take Webtor's list; None when it is none (nothing changes), else
        how many of its entries could not be read."""
        if not isinstance(answer, dict) or not isinstance(answer.get("files"), list) or not isinstance(answer.get("failed"), list):
            return None
        first, old, new = self.files is None, self.files or {}, {}
        failed = {h for h in answer["failed"] if isinstance(h, str)}
        if first and failed - {f.get("hash") for f in answer["files"] if isinstance(f, dict)}:
            # with nothing remembered a torrent would be missing: wait a little
            self.since = self.since or now
            if now - self.since < FIRST_WAIT:
                return None
        self.unsure = {h: t for h, t in self.unsure.items() if h in failed}
        of_torrent = {e["hash"]: e for e in old.values() if e["id"].startswith("tt")}
        bad, kept = 0, set()  # kept: once identified, now not: the list may be short
        for f in answer["files"]:
            e = self.entry(f, jwt_of)
            if e is None:
                bad += 1
                continue
            key = f"{e['hash']}/{e['idx']}"
            was, known = old.get(key), of_torrent.get(e["hash"])
            if known and e["id"].startswith("wtv:"):
                kept.add(e["hash"])
            if was is None and e["hash"] in failed:
                # a guess: taken when nothing better came for a while
                since = self.unsure.setdefault(e["hash"], 0 if first else now)
                if now - since <= DETAILS_WAIT or (known and known["type"] != e["type"]):
                    continue
            if was:
                lost = e["id"].startswith("wtv:") and was["id"].startswith("tt")
                if e["hash"] in failed or lost or (e["guess"] and was["id"] == e["id"] and not was["guess"]):
                    e = dict(was, jwt=e["jwt"], size=e["size"])
                elif e["id"] != was["id"] and e["id"].startswith("tt") and e["id"] not in self.details:
                    # identified at last: under its new name once that has details
                    e = dict(was, jwt=e["jwt"], size=e["size"], next=[e["type"], e["id"]])
            elif known and known["type"] == e["type"] == "series" and (e["id"].startswith("wtv:") or e["hash"] in failed):
                e |= {k: known[k] for k in ("id", "name", "year", "poster")}
            new[key] = e
        for key, was in old.items():
            if key not in new and (bad or was["hash"] in failed or was["hash"] in kept):
                new[key] = was
        self.files = new
        ids = {e["id"] for e in new.values()} | {e["next"][1] for e in new.values() if "next" in e}
        self.names = {i: n for i, n in self.names.items() if i in ids}
        for e in new.values():
            self.names.setdefault(e["id"], [clean_name(e["name"]), e["year"]])
        self.details = {i: d for i, d in self.details.items() if i in ids}
        self.waiting = {i: t for i, t in self.waiting.items() if i in ids and i not in self.details}
        if first:
            # Kodi may know all this already: list it, details or not
            self.waiting |= {i: 0 for i in ids if i.startswith("tt")}
        return bad

    @staticmethod
    def entry(f, jwt_of) -> dict | None:
        try:
            jwt = jwt_of(f["url"])
            kind, h, ext = f["type"], f["hash"], EXT_RE.search(f["file"])
            if not jwt or kind not in ("movie", "series") or not HASH_RE.fullmatch(h) or not ext:
                return None
            if not re.fullmatch(r"tt\d{1,10}|wtv:[0-9a-f]{40}", f["id"]):
                return None
            s, e = int(f.get("season") or 0), int(f.get("episode") or 0)
            return {
                "id": f["id"], "type": kind, "name": plain(f["name"]), "year": year_of(f.get("year")), "poster": https(f.get("poster")),
                "hash": h, "idx": int(f["idx"]), "ext": ext.group(0).lower(), "size": int(f["size"]), "added": int(f["added"]),
                "label": str(f.get("label") or ""), "season": s, "episode": e, "to": min(max(e, int(f.get("episode_to") or 0)), e + 20),
                "guess": bool(f.get("guess")), "jwt": jwt,
            }  # fmt: skip
        except (KeyError, TypeError, ValueError):
            return None

    def wanted(self, now: float) -> list[tuple[str, str]]:
        """(type, id) whose details are missing or may have grown."""
        out = {}
        for e in (self.files or {}).values():
            if "next" in e and e["next"][1] not in self.details:
                out[e["next"][1]] = e["next"][0]
            d = self.details.get(e["id"])
            if not e["id"].startswith("tt"):
                continue
            age = now - d["at"] if d else None
            new = d is not None and e["type"] == "series" and e["season"] > 0 and f"{e['season']}:{e['episode']}" not in d["episodes"]
            if age is None or age > DETAILS_AGE or (new and age > DETAILS_WAIT):
                out[e["id"]] = e["type"]
                if d is None:
                    self.waiting.setdefault(e["id"], now)
        return [(t, i) for i, t in out.items()]

    def put_details(self, id_: str, meta: dict, now: float) -> None:
        self.details[id_] = details_of(meta) | {"at": now}
        self.waiting.pop(id_, None)

    # --- what Kodi sees

    def build(self, now: float) -> None:
        movies: dict[str, dict] = {}
        shows: dict[str, dict] = {}
        shown = [
            e for e in (self.files or {}).values()
            if not e["id"].startswith("tt") or e["id"] in self.details or now - self.waiting.get(e["id"], now) > DETAILS_WAIT
        ]  # fmt: skip
        same: dict[tuple, int] = {}
        for e in shown:
            k = (e["id"], e["name"], e["season"], e["episode"])
            same[k] = same.get(k, 0) + 1
        for e in shown:
            twice = same[(e["id"], e["name"], e["season"], e["episode"])] > 1
            name, year = self.names[e["id"]]
            if e["type"] == "movie" and e["id"].startswith("wtv:"):
                name, year = clean_name(e["name"]), e["year"]  # several films in one torrent
            full = f"{name} ({year})" if year else name
            # decimal: Kodi takes files that differ in one letter a-d for parts
            tag = f"[{int(e['hash'][:8], 16)}-{e['idx']}]"
            if e["type"] == "movie":
                base = f"{full} {tag}"
                movies[base + e["ext"]] = {"entry": e}
                movies[base + ".nfo"] = {"text": self.movie_nfo(e, twice), "at": e["added"]}
                continue
            d = shows.setdefault(f"{full} [{e['id'].replace('wtv:', '')[:12]}]", {"tvshow.nfo": {"text": self.show_nfo(e, name), "at": 0}})
            mark = f"S{e['season']:02d}" + "".join(f"E{n:02d}" for n in range(e["episode"], e["to"] + 1))
            base = f"{mark} {name} {tag}"
            d[base + e["ext"]] = {"entry": e}
            d[base + ".nfo"] = {"text": self.episode_nfo(e, twice), "at": e["added"]}
        dates = {}
        for folder, files in shows.items():
            digest = hashlib.sha256("\n".join(sorted(files)).encode()).hexdigest()[:16]
            was = self.dates.get(folder)
            if was and was[0] == digest:
                dates[folder] = was
            else:  # lists show minutes
                dates[folder] = [digest, max(int(now), was[1] + 60 if was else 0)]
        self.dates = dates
        self.tree = {"movies": movies, "shows": shows}

    def version(self) -> str:
        """Changes exactly when Kodi has something to read."""
        h = hashlib.sha256("\n".join(sorted(self.tree["movies"])).encode())
        h.update(json.dumps(sorted(self.dates.items())).encode())
        return h.hexdigest()[:32]

    def find(self, segs: list[str]):
        """A folder's HTML (str), a file's node (dict), or None."""
        if not segs:
            return listing([("movies", None, 0), ("shows", None, 0)])
        node = self.tree.get(segs[0])
        if segs[0] == "shows" and len(segs) == 1:
            return listing([(n, None, self.dates[n][1]) for n in node])
        if segs[0] == "shows":
            node, segs = node.get(segs[1]), segs[1:]
        if node is None:
            return None
        if len(segs) == 1:
            return listing([
                (n, x["entry"]["size"], x["entry"]["added"]) if "entry" in x else (n, len(x["text"].encode()), x["at"]) for n, x in node.items()
            ])  # fmt: skip
        return node.get(segs[1]) if len(segs) == 2 else None

    # --- .nfo

    @staticmethod
    def facts(e: dict) -> str:
        gb = e["size"] / 1024**3
        return " · ".join(x for x in (e["label"], f"{gb:.1f} GB" if gb >= 1 else f"{gb * 1024:.0f} MB") if x)

    def common(self, e: dict, d: dict) -> list[str]:
        out = []
        if e["id"].startswith("tt"):
            out.append(f'<uniqueid type="imdb" default="true">{e["id"]}</uniqueid>')
        else:
            out.append(f'<uniqueid type="vault" default="true">{e["hash"]}</uniqueid>')
        poster = d.get("poster") or e["poster"]
        if poster:
            out.append(f'<thumb aspect="poster">{xml(poster)}</thumb>')
        if d.get("background"):
            out.append(f"<fanart><thumb>{xml(d['background'])}</thumb></fanart>")
        out += [f"<genre>{xml(g)}</genre>" for g in d.get("genres", [])]
        if re.fullmatch(r"\d{1,2}(\.\d)?", d.get("imdbRating", "")):
            out.append(f'<ratings><rating name="imdb" max="10" default="true"><value>{d["imdbRating"]}</value></rating></ratings>')
        if re.match(r"\d{4}-\d\d-\d\d", d.get("released", "")):
            out.append(f"<premiered>{d['released'][:10]}</premiered>")
        elif e["year"]:
            out.append(f"<year>{e['year']}</year>")
        out += [f"<actor><name>{xml(a)}</name></actor>" for a in d.get("cast", [])]
        return out

    def movie_nfo(self, e: dict, twice: bool) -> str:
        d = self.details.get(e["id"], {})
        out = [f"<title>{xml(e['name'] + (f' ({self.facts(e)})' if twice else ''))}</title>"] + self.common(e, d)
        out.append(f"<plot>{xml((d.get('description', '') + chr(10) + chr(10) + self.facts(e)).strip())}</plot>")
        m = re.match(r"(\d{1,4}) min", d.get("runtime", ""))
        if m:
            out.append(f"<runtime>{m.group(1)}</runtime>")
        out += [f"<director>{xml(x)}</director>" for x in d.get("director", [])]
        return nfo("movie", out)

    def show_nfo(self, e: dict, name: str) -> str:
        d = self.details.get(e["id"], {})
        return nfo("tvshow", [f"<title>{xml(e['name'] or name)}</title>"] + self.common(e, d) + [f"<plot>{xml(d.get('description', ''))}</plot>"])

    def episode_nfo(self, e: dict, twice: bool) -> str:
        eps = self.details.get(e["id"], {}).get("episodes", {})
        parts = []
        for n in range(e["episode"], e["to"] + 1):
            x = eps.get(f"{e['season']}:{n}", {}) if e["season"] else {}
            title = (x.get("title") or f"Episode {n}") + (f" ({self.facts(e)})" if twice else "")
            out = [f"<title>{xml(title)}</title>", f"<season>{e['season']}</season>", f"<episode>{n}</episode>"]
            out.append(f"<plot>{xml((x.get('plot', '') + chr(10) + chr(10) + self.facts(e)).strip())}</plot>")
            if re.fullmatch(r"\d{4}-\d\d-\d\d", x.get("aired", "")):
                out.append(f"<aired>{x['aired']}</aired>")
            if x.get("thumb"):
                out.append(f"<thumb>{xml(x['thumb'])}</thumb>")
            parts.append(nfo("episodedetails", out, head=not parts))
        return "".join(parts)


def nfo(root: str, lines: list[str], head: bool = True) -> str:
    return ('<?xml version="1.0" encoding="UTF-8"?>\n' if head else "") + f"<{root}>\n  " + "\n  ".join(lines) + f"\n</{root}>\n"
