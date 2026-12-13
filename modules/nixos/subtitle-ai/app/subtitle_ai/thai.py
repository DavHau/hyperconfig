"""Thai subtitle rules (Netflix Thai Timed Text Style Guide): at most 35
characters per line, tone marks and above/below vowels not counted; at
most 2 lines, broken on word boundaries (PyThaiNLP's newmm); at most 17
characters per second; no full stop (a space separates sentences)."""

from __future__ import annotations

import re
import unicodedata
from dataclasses import replace
from functools import lru_cache

from .srt import Cue

MAX_LINE = 35
MAX_LINES = 2
MAX_CPS = 17
MIN_GAP_MS = 84  # two frames at 23.976 fps between cues
MIN_DURATION_MS = 833  # 5/6 s, the guide's minimum event duration


def visible_len(text: str) -> int:
    """Characters that take horizontal space: combining marks (Thai tone
    marks, above/below vowels, sara am's nikhahit is spacing) don't count."""
    return sum(1 for ch in text if unicodedata.category(ch) not in ("Mn", "Me", "Cf"))


@lru_cache(maxsize=1)
def _tokenizer():
    from pythainlp.tokenize import word_tokenize  # heavy import, once

    return word_tokenize


def words(text: str) -> list[str]:
    """Break points: PyThaiNLP words for Thai runs, spaces kept as their own
    tokens (a space is a preferred break)."""
    return [t for t in _tokenizer()(text, engine="newmm", keep_whitespace=True) if t]


def no_full_stop(text: str) -> str:
    """Thai uses no full stop: drop sentence-final periods (not ellipses or
    decimals), a space separates sentences."""
    # a period followed by a space or the end, not part of an ellipsis
    # ("3.5" has no space after its point)
    text = re.sub(r"(?<!\.)\.(?!\.)(?=\s|$)", "", text)
    return re.sub(r"[ \t]+", " ", text).strip()


def _fill(tokens: list[str], width: int) -> list[str]:
    lines: list[str] = []
    cur = ""
    for tok in tokens:
        if tok.isspace():
            if cur:
                cur += " "
            continue
        if cur and visible_len(cur.rstrip() + tok) > width and visible_len(cur.strip()) > 0:
            lines.append(cur.strip())
            cur = tok
        else:
            cur += tok
    if cur.strip():
        lines.append(cur.strip())
    return lines


def _best_two(tokens: list[str]) -> tuple[str, str] | None:
    """The word boundary that splits `tokens` into two lines of at most
    MAX_LINE each with the shortest longer line (balanced; ties prefer a
    break at a space, then a shorter top line: Netflix's bottom-heavy
    pyramid)."""
    best = None
    for i in range(1, len(tokens)):
        a = "".join(tokens[:i]).strip()
        b = "".join(tokens[i:]).strip()
        if not a or not b:
            continue
        la, lb = visible_len(a), visible_len(b)
        if la > MAX_LINE or lb > MAX_LINE:
            continue
        at_space = tokens[i - 1].isspace() or tokens[i].isspace()
        key = (max(la, lb), 0 if at_space else 1, la > lb)
        if best is None or key < best[0]:
            best = (key, a, b)
    return None if best is None else (best[1], best[2])


def wrap(text: str) -> list[str]:
    """One cue's text -> lines. Speaker dashes (lines starting with "-")
    stay one line per speaker. Returns more than MAX_LINES lines only when
    the text cannot fit; the caller splits such a cue in time."""
    raw_lines = [ln.strip() for ln in text.split("\n") if ln.strip()]
    if len(raw_lines) >= 2 and all(ln.startswith(("-", "–")) for ln in raw_lines):
        out: list[str] = []
        for ln in raw_lines:
            out.extend(_fill(words(ln), MAX_LINE))
        return out
    flat = " ".join(raw_lines)
    if visible_len(flat) <= MAX_LINE:
        return [flat] if flat else []
    tokens = words(flat)
    two = _best_two(tokens)
    if two:
        return list(two)
    return _fill(tokens, MAX_LINE)


def _split_in_time(cue: Cue, lines: list[str]) -> list[Cue]:
    """A cue whose text needs more than two lines becomes consecutive cues
    of two lines each, its time shared by visible length."""
    chunks = [lines[i : i + MAX_LINES] for i in range(0, len(lines), MAX_LINES)]
    total = sum(visible_len("".join(c)) for c in chunks) or 1
    out, t = [], cue.start
    span = cue.end - cue.start
    for n, chunk in enumerate(chunks):
        if n == len(chunks) - 1:
            end = cue.end
        else:
            end = t + max(1, span * visible_len("".join(chunk)) // total)
        out.append(Cue(t, end, "\n".join(chunk)))
        t = end
    return out


def format_cues(cues: list[Cue], thai: bool = True) -> list[Cue]:
    """Translated cues -> the delivered file: Thai punctuation, line
    breaks, two lines per cue, and reading speed (a cue over MAX_CPS is
    extended into the silence after it, never over the next cue)."""
    shaped: list[Cue] = []
    for c in cues:
        text = no_full_stop(c.text) if thai else c.text.strip()
        if not text:
            continue
        lines = wrap(text) if thai else [ln for ln in text.split("\n") if ln.strip()]
        if thai and len(lines) > MAX_LINES:
            shaped.extend(_split_in_time(c, lines))
        else:
            shaped.append(replace(c, text="\n".join(lines)))
    out: list[Cue] = []
    for i, c in enumerate(shaped):
        nxt = shaped[i + 1].start - MIN_GAP_MS if i + 1 < len(shaped) else c.end + 10_000
        need = max(MIN_DURATION_MS, int(1000 * visible_len(c.text.replace("\n", "")) / MAX_CPS))
        end = c.end
        if end - c.start < need:
            end = max(end, min(c.start + need, nxt))
        out.append(replace(c, end=end))
    return out


def char_budget(cue: Cue) -> int:
    """The most characters a Thai cue of this duration should hold: 17 per
    second (after extending into the gap up to ~1 s), at most two full
    lines."""
    secs = (cue.end - cue.start) / 1000 + 0.5
    return max(8, min(MAX_LINE * MAX_LINES, int(secs * MAX_CPS)))
