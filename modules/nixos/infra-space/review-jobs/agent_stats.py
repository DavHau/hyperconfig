# agent-stats: aggregate numbers from hermes state.db files, read-only.
#
#   agent-stats [--days 7] [--json] DB...       one or more state.db files
#   agent-stats --som [--days 7] [--json]       every agent and profile on
#                                               som (run it there as root:
#                                               ssh som.d python3 - --som
#                                               < "$(command -v agent-stats)")
#   agent-stats --delegations DIR [--days 7]    the infra agent's delegation
#                                               manifests (live/*/manifest.json)
#   agent-stats --sample TOOL [-n 20] DB...     N random calls of TOOL ('*'
#                                               any) with the text around
#                                               them: message TEXT, read it
#                                               where it lives (on som for
#                                               som's agents), never copy it;
#                                               user messages as their length
#                                               only (--with-user: Dave's own)
#
# Without --sample it prints counts, sizes and durations only, never
# message text, so that output may leave som and go into notes (other
# people's agents in aggregate, ./SKILL.md). Per database: sessions by
# source and end reason, tokens (input, cache read/write, output) and cost, api
# calls, compactions, system prompt sizes; per tool: calls, result bytes
# (p50/p95/max), error-shaped results, latency (call to result), repeated
# identical calls in one session, and long same-tool chains.
#
# Nothing is written: a database is opened with mode=ro, or, when its
# -wal file is absent, with immutable=1. mode=ro alone creates the -wal
# and -shm files of a WAL database that has none (its agent stopped and
# closed it cleanly), and as root on som they would be root's files in
# another agent's state dir, which that agent then cannot open.
#
# --with-user only works on Dave's own agents (DAVES below, the owners in
# machines/som/hermes-agents.nix), and --sample skips the weekly review
# jobs' own sessions (their cwd under /home/infra/<job>), which hold what
# earlier runs sampled.
import argparse
import glob
import hashlib
import json
import os
import sqlite3
import sys
import time

# Agents (and their profiles) that are Dave's: user text may be printed.
DAVES = {"infra", "dave-hermes", "thaigersprint", "joe", "voice"}
# Sessions of the review jobs themselves (agent-job.nix: --in ~/<job>).
SKIP_CWDS = ("/home/infra/tool-health", "/home/infra/process-review", "/home/infra/build-perf")

SOM_GLOBS = [
    "/var/lib/hermes/*/state/.hermes/state.db",
    "/var/lib/hermes/*/state/.hermes/profiles/*/state.db",
]


def label(path):
    parts = os.path.realpath(path).split("/")
    if "profiles" in parts:
        i = parts.index("profiles")
        return f"{parts[4]}/{parts[i + 1]}" if len(parts) > 4 else path
    if len(parts) > 3 and parts[1:3] == ["var", "lib"] and parts[3] == "hermes":
        return parts[4] if len(parts) > 4 else path
    return path


def pct(xs, p):
    if not xs:
        return 0
    xs = sorted(xs)
    return xs[min(len(xs) - 1, int(len(xs) * p))]


def errorish(content):
    if not content:
        return False
    head = content[:400]
    return (
        '"success": false' in head
        or '"error": "' in head
        or ('"exit_code": ' in content[-200:] and '"exit_code": 0' not in content[-200:] and '"exit_code": null' not in content[-200:])
        or head.startswith("Error")
    )


def connect(path):
    # immutable=1 skips locking: a write by the agent during the read can
    # show as "malformed" for that database (exit 1); fine for weekly stats
    # of a stopped agent
    if os.path.exists(path + "-wal"):
        uri = f"file:{path}?mode=ro"
    else:
        uri = f"file:{path}?mode=ro&immutable=1"
    return sqlite3.connect(uri, uri=True, timeout=30)


def cols(con, table):
    return {r[1] for r in con.execute(f"pragma table_info({table})")}


def one_db(path, since):
    con = connect(path)
    out = {"db": label(path)}
    scols = cols(con, "sessions")
    tok = [c for c in ("input_tokens", "output_tokens", "cache_read_tokens", "cache_write_tokens", "api_call_count", "tool_call_count", "estimated_cost_usd") if c in scols]
    q = f"select source, coalesce(end_reason,''), count(*), {', '.join(f'coalesce(sum({c}),0)' for c in tok)} from sessions where started_at > ? or coalesce(ended_at, 0) > ? group by 1, 2"
    by_source = {}
    # session totals are lifetime totals of sessions active in the window
    # (a long chat started weeks ago counts whole); tools below count only
    # the window's messages
    for row in con.execute(q, (since, since)):
        src, reason, n = row[0], row[1], row[2]
        s = by_source.setdefault(src, {"sessions": 0, "end_reasons": {}, **{c: 0 for c in tok}})
        s["sessions"] += n
        s["end_reasons"][reason or "open"] = s["end_reasons"].get(reason or "open", 0) + n
        for c, v in zip(tok, row[3:]):
            s[c] += v
    for s in by_source.values():
        if "estimated_cost_usd" in s:
            s["estimated_cost_usd"] = round(s["estimated_cost_usd"], 2)
        r, w = s.get("cache_read_tokens", 0), s.get("cache_write_tokens", 0)
        s["cache_write_share"] = round(w / (r + w), 3) if r + w else 0
    out["sessions"] = by_source

    mcols = cols(con, "messages")
    if "_compressed_summary" in mcols:
        out["compactions"] = con.execute("select count(*) from messages where _compressed_summary=1 and timestamp > ?", (since,)).fetchone()[0]
    if "system_prompts" in {r[0] for r in con.execute("select name from sqlite_master where type='table'")}:
        sizes = [r[0] for r in con.execute("select length(prompt) from system_prompts")]
        out["system_prompt_chars"] = {"n": len(sizes), "p50": pct(sizes, 0.5), "max": max(sizes) if sizes else 0}

    # tool calls: assistant rows carry the calls (id, name, arguments),
    # tool rows the results (tool_call_id); stream both in id order
    calls = {}
    tools = {}
    chains = {}
    last = {}
    seen = {}
    cur = con.execute(
        "select session_id, role, tool_calls, tool_call_id, tool_name, length(content), "
        "substr(content,1,400) || '|' || substr(content,-200), timestamp from messages "
        "where timestamp > ? and (role='tool' or (role='assistant' and tool_calls is not null)) order by id",
        (since,),
    )
    for sid, role, tcs, tcid, tname, clen, snippet, ts in cur:
        if role == "assistant":
            try:
                lst = json.loads(tcs) or []
            except ValueError:
                continue
            if not isinstance(lst, list):
                continue
            for tc in lst:
                if not isinstance(tc, dict):
                    continue
                fn = tc.get("function") or {}
                name = fn.get("name") or "?"
                args = fn.get("arguments") or ""
                calls[tc.get("id")] = (name, ts)
                t = tools.setdefault(name, {"calls": 0, "bytes": [], "errors": 0, "latency": [], "repeats": 0, "arg_bytes": 0})
                t["calls"] += 1
                t["arg_bytes"] += len(args)
                h = hashlib.sha1(f"{sid}\0{name}\0{args}".encode()).digest()
                if h in seen:
                    t["repeats"] += 1
                seen[h] = True
                prev = last.get(sid)
                if prev and prev[0] == name:
                    last[sid] = (name, prev[1] + 1)
                else:
                    if prev and prev[1] >= 8:
                        chains[prev[0]] = chains.get(prev[0], 0) + 1
                    last[sid] = (name, 1)
        else:
            name, cts = calls.pop(tcid, (tname or "?", None))
            t = tools.setdefault(name, {"calls": 0, "bytes": [], "errors": 0, "latency": [], "repeats": 0, "arg_bytes": 0})
            t["bytes"].append(clen or 0)
            if errorish(snippet):
                t["errors"] += 1
            if cts is not None:
                t["latency"].append(ts - cts)
    for prev in last.values():
        if prev[1] >= 8:
            chains[prev[0]] = chains.get(prev[0], 0) + 1
    out["tools"] = {
        name: {
            "calls": t["calls"],
            "results": len(t["bytes"]),
            "result_bytes": sum(t["bytes"]),
            "result_p50": pct(t["bytes"], 0.5),
            "result_p95": pct(t["bytes"], 0.95),
            "result_max": max(t["bytes"]) if t["bytes"] else 0,
            "arg_bytes": t["arg_bytes"],
            "errorish": t["errors"],
            "latency_p50_s": round(pct(t["latency"], 0.5), 1),
            "latency_p95_s": round(pct(t["latency"], 0.95), 1),
            "identical_repeats": t["repeats"],
            "chains_ge8": chains.get(name, 0),
        }
        for name, t in sorted(tools.items(), key=lambda kv: -sum(kv[1]["bytes"]))
    }
    con.close()
    return out


def delegations(d, since):
    stats = {"delegations": 0, "tasks": {}, "durations_min": []}
    for m in glob.glob(os.path.join(d, "*", "manifest.json")):
        try:
            j = json.load(open(m))
        except (OSError, ValueError):
            continue
        try:
            start = time.mktime(time.strptime(j.get("started", ""), "%Y-%m-%d %H:%M:%S"))
        except ValueError:
            start = os.path.getmtime(m)
        if start < since:
            continue
        stats["delegations"] += 1
        for t in j.get("tasks", []):
            k = f"{t.get('status')}/{t.get('exit_reason')}"
            stats["tasks"][k] = stats["tasks"].get(k, 0) + 1
        try:
            end = time.mktime(time.strptime(j.get("completed", ""), "%Y-%m-%d %H:%M:%S"))
            stats["durations_min"].append(round((end - start) / 60))
        except ValueError:
            pass
    ds = stats.pop("durations_min")
    stats["duration_min"] = {"n": len(ds), "p50": pct(ds, 0.5), "p95": pct(ds, 0.95), "max": max(ds) if ds else 0}
    return stats


def show(res):
    for r in res:
        if "error" in r:
            print(f"== {r['db']}: {r['error']}")
            continue
        print(f"== {r['db']}  compactions={r.get('compactions', '?')}  system_prompt={r.get('system_prompt_chars')}")
        for src, s in sorted(r["sessions"].items()):
            print(f"  sessions {src}: {s}")
        print("  tool calls results KiB p50 p95 max err lat50 lat95 repeats chains>=8")
        for name, t in list(r["tools"].items())[:25]:
            print(
                f"  {name:<20} {t['calls']:>6} {t['results']:>6} {t['result_bytes'] // 1024:>7} {t['result_p50']:>6} {t['result_p95']:>7} {t['result_max']:>8} "
                f"{t['errorish']:>4} {t['latency_p50_s']:>6} {t['latency_p95_s']:>6} {t['identical_repeats']:>6} {t['chains_ge8']:>4}"
            )


def sample(path, since, tool, n, width, seed, with_user):
    """n random calls of `tool` (or any tool: '*') in the window, each with
    the assistant text before it, its arguments, its result and the
    assistant's next text, each cut to `width` chars; user messages as
    their length only unless with_user. For reading on som
    only: this prints message text."""
    import random

    if with_user and label(path).split("/")[0] not in DAVES:
        print(f"== {label(path)}: not Dave's agent, user messages as their length only")
        with_user = False
    con = connect(path)
    skip = " and ".join("coalesce(s.cwd, '') not like ?" for _ in SKIP_CWDS)
    q = (
        "select m.id, m.session_id, m.tool_call_id, m.tool_name from messages m join sessions s on s.id = m.session_id "
        f"where m.role='tool' and m.timestamp > ? and {skip}"
    )
    args = [since] + [c + "%" for c in SKIP_CWDS]
    if tool == "*":
        rows = con.execute(q, args).fetchall()
    else:
        rows = con.execute(q + " and m.tool_name = ?", args + [tool]).fetchall()
    rng = random.Random(seed)
    for mid, sid, tcid, tname in rng.sample(rows, min(n, len(rows))):
        print(f"=== {label(path)} session={sid} msg={mid} tool={tname}")
        ctx = con.execute(
            "select id, role, coalesce(content,''), coalesce(tool_calls,'') from messages where session_id=? and id between ? and ? order by id",
            (sid, mid - 6, mid + 3),
        ).fetchall()
        for cid, role, content, tcs in ctx:
            if role == "assistant" and tcs and tcid and tcid in tcs:
                try:
                    lst = json.loads(tcs) or []
                except ValueError:
                    lst = []
                if not isinstance(lst, list):
                    lst = []
                for tc in lst:
                    if isinstance(tc, dict) and tc.get("id") == tcid:
                        print(f"[call] {(tc.get('function') or {}).get('arguments', '')[:width]}")
                if content.strip():
                    print(f"[assistant] {content[:width]}")
            elif cid == mid:
                print(f"[result {len(content)} chars] {content[:width]}")
            elif role == "user" and content.strip() and abs(cid - mid) <= 3:
                # the person's own words: their length only, unless asked
                text = content[:width] if with_user else f"({len(content)} chars)"
                print(f"[user {'before' if cid < mid else 'after'}] {text}")
            elif role == "assistant" and content.strip() and abs(cid - mid) <= 3:
                print(f"[assistant {'before' if cid < mid else 'after'}] {content[:width]}")
    con.close()


def main():
    ap = argparse.ArgumentParser(prog="agent-stats")
    ap.add_argument("dbs", nargs="*")
    ap.add_argument("--days", type=float, default=7)
    ap.add_argument("--som", action="store_true", help="every state.db of som's agents and profiles")
    ap.add_argument("--delegations", metavar="DIR")
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--sample", metavar="TOOL", help="print N random calls of TOOL ('*' = any) with their context: message TEXT, read it where it lives, never copy it")
    ap.add_argument("-n", type=int, default=20)
    ap.add_argument("--width", type=int, default=600)
    ap.add_argument("--seed", type=int, default=None)
    ap.add_argument("--with-user", action="store_true", help="--sample: print user messages too (Dave's own agents only: DAVES)")
    a = ap.parse_args()
    since = time.time() - a.days * 86400
    if a.delegations:
        print(json.dumps(delegations(a.delegations, since), indent=1))
        return
    paths = list(a.dbs)
    if a.som:
        for g in SOM_GLOBS:
            paths += sorted(glob.glob(g))
    if not paths:
        ap.error("no database")
    failed = False
    if a.sample:
        for p in paths:
            try:
                sample(p, since, a.sample, a.n, a.width, a.seed, a.with_user)
            except sqlite3.Error as e:
                print(f"== {label(p)}: {e}")
                failed = True
        sys.exit(1 if failed else 0)
    res = []
    for p in paths:
        try:
            res.append(one_db(p, since))
        except sqlite3.Error as e:
            res.append({"db": label(p), "error": str(e)})
            failed = True
    if a.json:
        print(json.dumps(res, indent=1))
    else:
        show(res)
    # an unreadable database fails the run (after the others' output)
    sys.exit(1 if failed else 0)


main()
