"""SubRip parsing and writing, plus the cleanup an OpenSubtitles file needs
(ads, encodings, stray markup) before it is translated."""

from __future__ import annotations

import re
from dataclasses import dataclass, replace

_TIME = re.compile(
    r"(\d{1,2}):(\d{2}):(\d{2})[,.](\d{1,3})\s*-->\s*(\d{1,2}):(\d{2}):(\d{2})[,.](\d{1,3})"
)
_TAG = re.compile(r"</?(?:i|b|u|font)(?:\s[^>]*)?>|\{\\[^}]*\}", re.IGNORECASE)
# Cues OpenSubtitles and rippers insert: links, "subtitles by", "synced by".
_AD = re.compile(
    r"(https?://|www\.|\.(com|org|net|link|io|tv)\b|opensubtitles|osdb|subscene|"
    r"addic7ed|yify|subtitles?\s+(by|ripped|downloaded)|sync(ed|hronized)?\s+(and|&|by)|"
    r"corrected\s+by|watch\s+online|advertise\s+your\s+product|api\.)",
    re.IGNORECASE,
)


@dataclass(frozen=True)
class Cue:
    start: int  # milliseconds
    end: int
    text: str  # lines joined with "\n"


def _ms(h: str, m: str, s: str, frac: str) -> int:
    return ((int(h) * 60 + int(m)) * 60 + int(s)) * 1000 + int(frac.ljust(3, "0")[:3])


def fmt_time(ms: int) -> str:
    ms = max(0, ms)
    h, rest = divmod(ms, 3_600_000)
    m, rest = divmod(rest, 60_000)
    s, rest = divmod(rest, 1000)
    return f"{h:02d}:{m:02d}:{s:02d},{rest:03d}"


def decode(raw: bytes, hint: str | None = None) -> str:
    """Bytes of a subtitle file -> text: BOMs, UTF-8, the declared encoding,
    then cp1252 (never fails)."""
    if raw.startswith(b"\xef\xbb\xbf"):
        return raw[3:].decode("utf-8", "replace")
    if raw.startswith((b"\xff\xfe", b"\xfe\xff")):
        return raw.decode("utf-16", "replace")
    try:
        return raw.decode("utf-8")
    except UnicodeDecodeError:
        pass
    if hint:
        try:
            return raw.decode(hint)
        except (LookupError, UnicodeDecodeError):
            pass
    return raw.decode("cp1252", "replace")


def parse(text: str) -> list[Cue]:
    """Lenient SRT reader: blocks separated by blank lines, a timing line
    anywhere in the block's first two lines; index numbers optional."""
    text = text.replace("\r\n", "\n").replace("\r", "\n").lstrip("\ufeff")
    cues: list[Cue] = []
    for block in re.split(r"\n\s*\n", text):
        lines = [ln for ln in block.split("\n")]
        while lines and not lines[0].strip():
            lines.pop(0)
        if not lines:
            continue
        for i, ln in enumerate(lines[:2]):
            m = _TIME.search(ln)
            if m:
                start = _ms(*m.groups()[:4])
                end = _ms(*m.groups()[4:])
                body = "\n".join(x.rstrip() for x in lines[i + 1 :]).strip()
                if body and end > start:
                    cues.append(Cue(start, end, body))
                break
    cues.sort(key=lambda c: (c.start, c.end))
    return cues


def write(cues: list[Cue]) -> str:
    out = []
    for i, c in enumerate(cues, 1):
        out.append(f"{i}\n{fmt_time(c.start)} --> {fmt_time(c.end)}\n{c.text}\n")
    return "\n".join(out)


def strip_markup(text: str) -> str:
    return _TAG.sub("", text)


def clean(cues: list[Cue]) -> list[Cue]:
    """Drop ad/credit cues and markup; keep the dialogue."""
    out = []
    for c in cues:
        t = strip_markup(c.text).strip()
        if not t or _AD.search(t):
            continue
        # the English file is served as is: no markup, no timing lines
        t = "\n".join(x for x in (sanitize_line(ln) for ln in t.split("\n")) if x)
        if t:
            out.append(replace(c, text=t))
    return out


def sanitize_line(text: str) -> str:
    """One line of model output made safe to place inside a cue: no control
    characters, no markup, nothing that could read as a timing line or end
    the cue (blank line)."""
    text = "".join(ch for ch in text if ch == " " or (ch.isprintable() and ch not in "\u2028\u2029"))
    text = text.replace("-->", "→").replace("<", "‹").replace(">", "›").replace("{", "(").replace("}", ")")
    return re.sub(r"\s+", " ", text).strip()
