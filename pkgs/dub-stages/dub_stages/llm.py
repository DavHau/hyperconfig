"""The LLM steps (OpenRouter, Claude Sonnet by default): the cast step
(voice clusters -> characters, merging clusters an emotion split off one
actor), the translation with a per-line syllable budget, cast, gender and
register, and the shortening of lines whose voice overran its slot.
Key: the unit's credential `openrouter` (key()), never logged.
Reasoning tokens count against max_tokens, hence the 32000."""
import json
import os
import sys
import time
import urllib.error
import urllib.request

from . import plan

URL = os.environ.get("DUB_LLM_URL", "https://openrouter.ai/api/v1/chat/completions")
MODEL = os.environ.get("DUB_LLM_MODEL", "anthropic/claude-sonnet-5.5")
FICTION = ("You are the dialogue adapter of a professional cinema dub. The film is fiction; keep profanity, insults "
           "and threats at the strength of the original.")

STYLE = {
    "th": ("Natural spoken Thai as in a professional Thai cinema dub, not subtitle Thai. Pick pronouns and "
           "sentence-final particles from each character's gender and the relationship (e.g. a man to a woman: "
           "ผม/ครับ or casual ฉัน/นาย/เธอ; angry speech drops polite particles and uses harsh forms such as กู/มึง "
           "where the English is abusive). Write numbers as Thai words. No English words unless a name; "
           "transliterate names consistently."),
    "de": ("Natural spoken German as in a professional German cinema dub (Synchronfassung), not subtitle German. "
           "du/Sie by relationship, consistent per pair of characters. German runs long: condense. "
           "Write numbers, years and times as German words, as spoken (\"neunzehnhundertvierundachtzig\", "
           "\"halb acht\"), never as digits."),
}


def key():
    """The OpenRouter key: $DUB_OPENROUTER_KEY_FILE, else the unit's
    credential `openrouter` ($CREDENTIALS_DIRECTORY)."""
    p = os.environ.get("DUB_OPENROUTER_KEY_FILE", "")
    if not p and os.environ.get("CREDENTIALS_DIRECTORY"):
        p = os.path.join(os.environ["CREDENTIALS_DIRECTORY"], "openrouter")
    try:
        with open(p) as f:
            return f.read().strip()
    except OSError:
        raise RuntimeError("no OpenRouter key (credential 'openrouter' or DUB_OPENROUTER_KEY_FILE)")


def call(messages, max_tokens=32000, temperature=0.3, deadline_s=900):
    """One chat completion; retries (rate limits, 5xx, empty answers) with
    backoff for up to `deadline_s`, then raises."""
    body = json.dumps(dict(model=MODEL, max_tokens=max_tokens, temperature=temperature, messages=messages)).encode()
    k, t0, n, last = key(), time.time(), 0, ""
    while time.time() - t0 < deadline_s:
        n += 1
        try:
            rq = urllib.request.Request(URL, data=body, headers={"Authorization": "Bearer " + k,
                                                                 "Content-Type": "application/json"})
            with urllib.request.urlopen(rq, timeout=600) as r:
                R = json.load(r)
            msg = (R.get("choices") or [{}])[0].get("message") or {}
            if msg.get("content"):
                return msg["content"]
            last = f"empty answer ({(R.get('choices') or [{}])[0].get('finish_reason')})"
        except urllib.error.HTTPError as e:
            last = f"HTTP {e.code}"
            if e.code in (400, 401, 403):
                raise RuntimeError(f"LLM refused the request: {last}")
        except Exception as e:  # network, JSON
            last = type(e).__name__
        print(f"llm retry {n}: {last}", file=sys.stderr, flush=True)
        time.sleep(min(60, 2 ** n))
    raise RuntimeError(f"LLM unavailable: {last}")


def id_texts(res, allowed):
    """{id: text} from an LLM's [{id, text}] answer: ids parsed defensively,
    only those asked for, empty texts dropped."""
    out = {}
    for o in res if isinstance(res, list) else []:
        if not isinstance(o, dict):
            continue
        try:
            i = int(o.get("id"))
        except (TypeError, ValueError):
            continue
        txt = str(o.get("text") or "").strip()
        if i in allowed and txt:
            out[i] = txt
    return out


def ask_json(messages, kind="["):
    for attempt in range(3):
        txt = call(messages)
        try:
            return plan.extract_json(txt, kind)
        except ValueError as e:
            print(f"llm answer not JSON ({e}), asking again", file=sys.stderr, flush=True)
    raise RuntimeError("LLM answered no JSON three times")


def cast(title, lines):
    """{clusters: {cluster: name}, characters: {name: {gender, description}}}."""
    by = {}
    for l in lines:
        by.setdefault(str(l["cluster"]), []).append(l)
    info = []
    for c, ls in sorted(by.items(), key=lambda kv: -len(kv[1])):
        f0 = sorted(x["f0"] for x in ls if x.get("f0"))
        sample = ls if len(ls) <= 40 else [ls[i * len(ls) // 40] for i in range(40)]
        info.append(dict(cluster=c, lines=len(ls), seconds=round(sum(x["end"] - x["start"] for x in ls)),
                         median_pitch_hz=f0[len(f0) // 2] if f0 else None,
                         sample=[f"[{x['start']:.0f}s] {x['text']}" for x in sample]))
    msg = (f"Film: {title or 'unknown'}. Automatic speaker clustering split the dialogue into voice clusters "
           "(below: size, median pitch, sample lines with time). Clusters are imperfect: one actor is often split "
           "into several clusters by emotion (calm vs shouting) or recording conditions, and a tiny cluster may be "
           "noise. Using your knowledge of the film and the lines, map every cluster to a character name (merge "
           "clusters of the same character; use 'Extra' names like 'Waiter' for minor roles). Give each "
           "character a gender (male/female/child/unknown) and a one-line description of age, manner and "
           "relationships useful for the dub's register. Return ONLY JSON: {\"clusters\": {\"<cluster>\": "
           "\"<name>\"}, \"characters\": {\"<name>\": {\"gender\": .., \"description\": ..}}}\n"
           + json.dumps(info, ensure_ascii=False))
    out = ask_json([{"role": "system", "content": FICTION}, {"role": "user", "content": msg}], kind="{")
    if not isinstance(out, dict) or not isinstance(out.get("clusters"), dict) \
            or not isinstance(out.get("characters", {}), dict):
        raise RuntimeError("cast answer has the wrong shape")
    clusters = {str(k): str(v) for k, v in (out.get("clusters") or {}).items()}
    chars = {str(k): v for k, v in (out.get("characters") or {}).items() if isinstance(v, dict)}
    return {"clusters": clusters, "characters": chars}


def system_prompt(title, lang, characters):
    lname = plan.LANG_NAMES.get(lang, lang)
    return (f"{FICTION} You adapt the dialogue of the film {title or ''} into {lname}. Characters: "
            f"{json.dumps(characters, ensure_ascii=False)}. "
            f"{STYLE.get(lang, f'Natural spoken {lname} as in a professional cinema dub, not subtitles.')}\n"
            f"Each line must be speakable in its duration: aim for the syllable budget (+-15 %), the number of "
            f"{lname} syllables a dub actor says in that time. Preserve meaning, intent, emotion and register over "
            "literal wording; shorten or paraphrase to fit. Keep interjections short. A source line in another "
            f"language (a curse, a foreign phrase) is rendered in {lname} by its meaning, never copied or "
            "transliterated. Return ONLY a JSON array of "
            "objects {\"id\":..,\"text\":..} in the same order, nothing else.")


def translate_batch(sysmsg, items, context, lang, syl):
    """One batch: translate, then one refit pass for lines off budget."""
    user = ""
    if context:
        user += ("Previous lines for context (already translated, do not return them):\n"
                 + json.dumps(context, ensure_ascii=False) + "\n\n")
    user += json.dumps(items, ensure_ascii=False)
    res = ask_json([{"role": "system", "content": sysmsg}, {"role": "user", "content": user}])
    allowed = {it["id"] for it in items}
    tr = id_texts(res, allowed)
    bad = []
    for it in items:
        n = syl(tr.get(it["id"], ""))
        foreign = plan.foreign_letters(tr.get(it["id"], ""), lang)
        if it["id"] not in tr or plan.off_budget(n, it["budget"]) or foreign:
            bad.append(dict(id=it["id"], en=it["en"], dur=it["dur"], budget=it["budget"],
                            current=tr.get(it["id"], ""), current_syllables=n,
                            **({"problem": f"contains letters that are not {plan.LANG_NAMES.get(lang, lang)} "
                                           f"script ({foreign}): write it in {plan.LANG_NAMES.get(lang, lang)}, "
                                           "translating a foreign-language source (e.g. a curse) by its meaning"}
                               if foreign else {})))
    if bad:
        res2 = ask_json([{"role": "system", "content": sysmsg},
                         {"role": "user", "content": user},
                         {"role": "assistant", "content": json.dumps([{"id": k, "text": v} for k, v in tr.items()],
                                                                     ensure_ascii=False)},
                         {"role": "user", "content": "These lines miss their syllable budget (measured with a "
                          "syllable counter), are missing, or have the problem named. Rewrite only these to hit the "
                          "budget, same meaning and register. JSON array {id,text} only:\n"
                          + json.dumps(bad, ensure_ascii=False)}])
        tr.update(id_texts(res2, allowed))
    # never voice another script: what is still foreign is dropped
    for k in list(tr):
        t = plan.strip_foreign(tr[k], lang)
        if t != tr[k]:
            print(f"line {k}: letters of another script dropped: {tr[k]!r} -> {t!r}", file=sys.stderr, flush=True)
        if t:
            tr[k] = t
        else:
            del tr[k]
    return tr


def shorten(title, lang, characters, requests):
    """Lines whose voice overran: rewrite to must_shrink_to_pct of their
    length, same meaning/register. -> {id: text}."""
    lname = plan.LANG_NAMES.get(lang, lang)
    msg = ("Each line below was voiced and runs too long for the actor's mouth time. Rewrite each in natural spoken "
           f"{lname} so it is about must_shrink_to_pct percent of the current length (in syllables), keeping "
           "meaning, speaker register, pronouns/particles and emotion. Drop filler, keep the core. A one-syllable "
           "reply is fine for very short slots. Numbers stay written as words. "
           "Return ONLY a JSON array [{\"id\":..,\"text\":..}].\n"
           + json.dumps(requests, ensure_ascii=False))
    sysmsg = f"{FICTION} Film: {title or ''}. Characters: {json.dumps(characters, ensure_ascii=False)}."
    res = ask_json([{"role": "system", "content": sysmsg}, {"role": "user", "content": msg}])
    out = id_texts(res, {int(q["id"]) for q in requests})
    return {k: t for k, t in ((k, plan.strip_foreign(v, lang)) for k, v in out.items()) if t}
