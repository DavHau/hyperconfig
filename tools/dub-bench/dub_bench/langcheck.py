"""Cheap per-line checks for the 'simple' errors of a dub line, no model:
the translated text in the wrong script or language, English left
untranslated, and a take whose back-transcription does not match the text.

  text_issues(text, source=None, lang="de") -> [issue, ...]
    script     characters outside the target's script (Latin for German):
               '丢!' (Chinese), Cyrillic, Thai ...
    english    the text reads as English (English function words dominate)
               or equals the English source line
    empty      no letters at all
  take_issues(text, hyp, cer, lid=None, lang="de") -> [issue, ...]
    cer        the take's back-transcription is far from the text (>= 0.5)
    lang       a language-ID of the take (e.g. Whisper's) says it is not the
               target language (P(target) < 0.5 and another language > 0.5)
"""
import re
import unicodedata

EN_WORDS = set("""the a an and or but of to in on at for with from by is are was were be been being have has had do
does did not no yes you your i me my we our they them their he him his she her it its this that these those what
which who whom whose where when why how all any some can could will would shall should may might must just only
very really about into over under again there here than then so if because as until while okay ok hey
don't doesn't didn't can't won't isn't aren't wasn't i'm you're it's that's what's let's i'll i've we're they're
even know get got go going come want need think tell said say see look like make good right well now never always
something nothing everything one two out up down off back""".split())
DE_WORDS = set("""der die das den dem des ein eine einen einem einer und oder aber nicht ich du er sie es wir ihr
mich dich mir dir uns euch ist sind war waren bin bist hat habe hast haben wird werden kann können muss müssen
soll will wollen mit von zu auf für aus bei nach über unter vor in im am an noch schon nur auch so wie was wer
wo wann warum doch mal ja nein hier da dort kein keine sein seine mein meine dein deine""".split())
# words both languages share; they say nothing
SHARED = {"in", "so", "was", "an", "hand", "man", "will", "die", "also", "um", "bin", "hat", "war", "hier", "da",
          "ok", "okay", "hey", "oh", "ah", "mal", "name"}


def _script(ch):
    try:
        n = unicodedata.name(ch)
    except ValueError:
        return "?"
    return n.split()[0]


def letters(text):
    return [c for c in text if c.isalpha()]


def foreign_script(text, allowed=("LATIN",)):
    """The non-Latin letters of a text (for Latin-script targets)."""
    return [c for c in letters(text) if _script(c) not in allowed]


def words(text):
    return re.findall(r"[a-zA-ZäöüÄÖÜß']+", text.lower())


def english_share(text):
    """(English function words, German function words) among the words."""
    w = [x for x in words(text) if x not in SHARED]
    return sum(x in EN_WORDS for x in w), sum(x in DE_WORDS for x in w), len(w)


def text_issues(text, source=None, lang="de"):
    out = []
    t = (text or "").strip()
    if not letters(t):
        return ["empty"]
    if lang in ("de", "en", "fr", "es", "it", "nl", "pt", "pl"):
        fs = foreign_script(t)
        if fs:
            out.append("script")
    if lang == "de":
        en, de, n = english_share(t)
        norm = lambda s: re.sub(r"\W+", " ", (s or "").lower()).strip()  # noqa: E731
        same = source and norm(t) == norm(source) and en >= 1     # names alone ("Oh, Garibaldi.") stay
        if (n >= 3 and en >= 2 and en > 2 * de) or same:
            out.append("english")
    return out


def take_issues(text, hyp, cer, lid=None, lang="de", cer_bad=0.5):
    out = []
    if cer is not None and cer >= cer_bad and len(letters(text or "")) >= 4:
        out.append("cer")
    if lid:
        pt = lid.get(lang, 0.0)
        other = max(((k, v) for k, v in lid.items() if k != lang), key=lambda kv: kv[1], default=(None, 0.0))
        if pt < 0.5 and other[1] > 0.5:
            out.append(f"lang:{other[0]}")
    return out
