"""Removes films from Webtor's vault that nobody has played for N days.

`track` (every 10 min) reads what was played from the journal and keeps one
clock per vault film; `gc` (daily) gives back the pledge of each film whose
clock reached N days. Webtor's own reaper then deletes it. This program only
talks to Webtor's API: it has no access to the films or the database.
`dry-run` prints what gc would do and when, and changes nothing.
Rules, sources and their reasons: ../vault-gc.nix and
docs/webtor-vault-storage.md ("Films nobody watches").

State (state.json, 0600): per film a time, never who played it.
`clock` counts tracked seconds. A tick adds the time since the last one, at
most MAX_STEP, so neither a clock jump nor a pause makes a film due.
"""
import contextlib
import fcntl
import functools
import hashlib
import http.client
import json
import os
import re
import secrets
import socket
import ssl
import struct
import subprocess
import sys
import threading
import time
import traceback
import urllib.parse

DAY = 86400
GIB = 2**30
MAX_STEP = 2 * 3600        # most a tick may add to the clock
SESSION_GAP = 30 * 60      # requests closer than this are one sitting
PLAY_SECONDS = 180         # played: this long and this much ...
PLAY_BYTES = 20 * 10**6
PLAY_BYTES_ALONE = 60 * 10**6    # ... or this much at any speed
PLAY_SHARE = 0.5           # ... or this much of one video file
QUIET = 12 * 3600          # no removal this soon after any request
NOTICE_DAYS = 3            # a film is listed as due on this many runs first
MAX_SHARE = 0.25           # most of the vault one run removes ...
MIN_BATCH = 3              # ... but always up to this many
HOLD_SHARE = 0.5           # this much due at once: stop and alert first
LAST_LOOK = 23 * 3600      # the record is tested again before the reaper
OVERDUE = 23.5 * 3600      # not tested by then: the film is taken back
OUTAGE = 3600              # no run for this long: a test before it is void
REAP_AGE = DAY             # Webtor's reaper, at each full hour, deletes what
                           # was released longer ago, by the wall clock
REAPS = 2                  # full hours seen since (count_reaps): it is deleted
CLOSE = 15 * 60            # two runs with no outage between them
LEAVING = 36 * 3600        # then a playback stores it again, until this age
PROBLEM_SECONDS = DAY      # how long a hole in the record is reported
CANARY_DAYS = 3            # longest the record may go unproven
CANARY_BYTES = 65536
RESTART_SECONDS = 120      # `track` waits this long for a Webtor that restarts
TRY_AGAIN = 75             # exit status: systemd starts `track` again at once
MARK = "vault-gc-canary"
JOURNALS = ("/var/log/journal", "/run/log/journal")
KEPT = "/var/log/webtor-vault-gc-journal"    # keep(): links to journal files
KEPT_BYTES = 2 * GIB       # most of what only the links hold; more is a gap
MACHINE_ID = "/etc/machine-id"
HASH = re.compile(r"[0-9a-f]{40}")
FIELD = re.compile(r'(\w+)=("(?:[^"\\]|\\.)*"|\S*)')
DUB = re.compile(r"\bplayed infohash=([0-9a-f]{40}) bytes=(\d+)(?: job=(\d+) of=(\d+))?$")
# nuvio-addon: a player was opened on this film, whatever it streams from
OPENED = re.compile(r"^opened infohash=([0-9a-f]{40}|unknown)$")
NEED = re.compile(r"\bneeds infohash=([0-9a-f]{40})$")
# requests by this host's own services and agents, not by a viewer
MACHINES = {"127.0.0.1", "localhost", "[::1]", "10.235.0.1"}
# torrent-http-proxy edges that carry no film (subtitles, probes, posters)
NOT_FILM = {"srt2vtt", "external-proxy", "content-prober-http", "subtitle-translate", "video-info"}


class Problem(Exception):
    """The record or Webtor cannot be trusted now: remove nothing."""


class NotYet(Problem):
    """Webtor does not answer: normal while the host boots, a fault later."""


class Blind(Problem):
    """The record does not show what is played."""


def log(msg):
    print(msg, flush=True)


# --- the journal --------------------------------------------------------------

def file_key(path):
    """Stands for a file's name: names are not kept."""
    return hashlib.sha256(path.strip("/").encode("utf-8", "replace")).hexdigest()[:16]


def unquoted(v):
    """A field's value without the escapes of Go's %q."""
    if "\\" not in v:
        return v
    try:
        return json.loads(f'"{v}"')
    except ValueError:
        return v


def parse(message):
    """One log line as an event, or None: {kind: start|end|dub|need|open, hash,
    viewer, bytes, seconds, mark, file, of}; `file` stands for the file's
    name, `of` is its size where the line has it."""
    if isinstance(message, list):    # journalctl's form of a line that is no UTF-8
        message = bytes(message).decode("utf-8", "replace")
    if not isinstance(message, str):
        return None
    m = DUB.search(message)
    if m:
        return {"kind": "dub", "hash": m[1], "viewer": True, "bytes": int(m[2]), "seconds": 60.0, "mark": "",
                "file": f"dub {m[3]}", "of": int(m[4] or 0)}
    m = OPENED.search(message)
    if m:
        return {"kind": "open", "hash": m[1], "viewer": True, "bytes": 0, "seconds": 0.0, "mark": ""}
    m = NEED.search(message)
    if m:
        return {"kind": "need", "hash": m[1], "viewer": False, "bytes": 0, "seconds": 0.0, "mark": ""}
    if "InfoHash=" not in message:
        return None
    f = {}
    for k, v in FIELD.findall(message):
        f.setdefault(k, v[1:-1] if v.startswith('"') else v)
    h = f.get("InfoHash", "").lower()
    if not HASH.fullmatch(h):
        return None
    host = re.sub(r":\d+$", "", f.get("Host", ""))
    mark = re.search(MARK + r"=([0-9a-f]+)", f.get("URL", ""))
    ev = {"hash": h, "viewer": host not in MACHINES, "mark": mark[1] if mark else "", "bytes": 0, "seconds": 0.0,
          "file": file_key(unquoted(f.get("Path", ""))), "of": 0}
    if f.get("msg") == "location resolved":
        return ev | {"kind": "start"}
    if "edge" not in f or "bytes" not in f or "duration" not in f:
        return None
    viewer = ev["viewer"] and f.get("source") != "internal" and f.get("role") != "vault" and f["edge"] not in NOT_FILM
    return ev | {"kind": "end", "viewer": viewer, "bytes": int(f["bytes"]), "seconds": float(f["duration"])}


def journalctl(paths, *args):
    """The lines of these journal files as journalctl's JSON objects. With
    `--file` it fails when it cannot open one of them. Without, it leaves such
    files out, exits 0 and names only one of them per kind of error."""
    cmd = ["journalctl", "--quiet", "--all", "--output=json", "--output-fields=MESSAGE", *args, *(f"--file={p}" for p in paths)]
    with (open(os.memfd_create("stderr"), "w+", errors="replace") as err,
          subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=err, text=True, errors="replace") as p):
        timer = threading.Timer(300, p.kill)
        timer.start()
        try:
            for line in p.stdout:
                yield json.loads(line)
        except BaseException:
            p.kill()
            raise
        finally:
            timer.cancel()
        code = p.wait()
        err.seek(0)
        said = " ".join(err.read(500).split())
        if code != 0:
            raise Problem(f"journalctl failed for {args[0]} ({code}): {said}")
        if said:
            log(f"journalctl for {args[0]}: {said}")


def opens(paths):
    """Whether journalctl can open every one of these files."""
    try:
        code = subprocess.run(["journalctl", "--quiet", "--header", *(f"--file={p}" for p in paths)],
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=60).returncode
    except (subprocess.TimeoutExpired, OSError) as e:
        raise Problem(f"journalctl does not run: {type(e).__name__}") from e
    if code < 0:
        raise Problem(f"journalctl was killed ({code})")
    return code == 0


def openable(paths):
    """(the files journalctl can open, file_mark() of the lost ones: those it
    cannot open, and the given_up() ones, as what they held may be
    unreadable)"""
    bad = [] if opens(paths) else [p for p in paths if not opens([p])]
    if bad:
        time.sleep(0.2)    # journald may just be creating or growing it
        bad = [p for p in bad if not opens([p])]
    return [p for p in paths if p not in bad], {file_mark(p) for p in paths if p in bad or given_up(p)}


def file_mark(path):
    """Stands for a lost file: its header may be unreadable, its name changes
    once more when journald gives it up."""
    st = os.stat(path)
    return f"{st.st_ino}.{st.st_mtime_ns}"


def only_kept(path):
    return os.path.dirname(path) == KEPT


def given_up(path):
    """Whether journald found this file damaged, after a crash for example. It
    is `.journal~` then; a link of keep() has another name, but journald never
    closed the file (the header's state is not STATE_ARCHIVED)."""
    if not only_kept(path):
        return path.endswith("~")
    with open(path, "rb") as f:
        return f.read(17)[16:] != b"\2"


def journal_files():
    """({file id: (path, seqnum id, entries, first seqnum)}, all paths) of
    journald's files. The id is in the header and stays when a file is
    archived (renamed). Also those only keep() still has: journald deleted
    them. FileNotFoundError: one went during the look."""
    with open(MACHINE_ID) as f:
        machine = f.read().strip()
    out, paths, inodes = {}, [], set()
    for d in (*(os.path.join(d, machine) for d in JOURNALS), KEPT):
        try:
            names = sorted(os.listdir(d))
        except FileNotFoundError:
            continue
        for name in names:
            if not name.endswith((".journal", ".journal~")):
                continue
            path = os.path.join(d, name)
            inode = os.stat(path).st_ino
            if d == KEPT and inode in inodes:
                continue
            inodes.add(inode)
            paths.append(path)
            try:
                if given_up(path):
                    continue
                with open(path, "rb") as f:
                    head = f.read(176)
            except PermissionError:
                # stays so for one archived before systemd-tmpfiles gave
                # /var/log/journal its group (first boot, the clock set
                # back): lost, as openable() finds
                continue
            if len(head) == 176:
                entries, _, first = struct.unpack_from("<QQQ", head, 152)
                out[head[24:40].hex()] = (path, head[72:88].hex(), entries, first)
    return out, paths


def seqnum_id(cursor):
    return cursor.split(";")[0].removeprefix("s=")


def passed(i, seqnums, last, cursor):
    """Whether the record is past the file `i` (its last line's number is
    `last`) with this cursor, so that nobody needs it any more."""
    at, _, needed = cursor.partition(" ~")[0].removeprefix("@").partition(" ")
    number = re.search(r";i=([0-9a-f]+)", at)
    return bool(number) and i not in needed.split(",") and (seqnums != seqnum_id(at) or last <= int(number[1], 16))


def keep(uids, cursors):
    """As root, a unit of its own before each `track`: hard links to
    system.journal and to the journal files of the recorded units' users.
    journald deletes archived files with the lowest first number first, and that is the file of a quiet
    unit: when all files are rotated at once (the clock set back at a boot),
    it goes in the same moment, with what was not read yet. A file with
    another link keeps its content (systemd's unlinkat_deallocate()). A link
    goes when journald has deleted the file and the record is past it
    (`cursors`). They take up to KEPT_BYTES beside the journal's own limit;
    over that, when a record stands still, the oldest go first."""
    cursors = [c for unit, c in cursors.items() if unit in uids]    # another one stands still for ever
    with open(MACHINE_ID) as f:
        d = os.path.join(JOURNALS[0], f.read().strip())
    mine = re.compile(rf"system\.journal|user-({'|'.join(str(u) for u in sorted(set(uids.values())))})(@.*)?\.journal~?")
    for _ in range(5):
        renamed = False
        for name in os.listdir(d):
            if mine.fullmatch(name):
                path = os.path.join(d, name)
                try:
                    inode = os.stat(path).st_ino
                    link = os.path.join(KEPT, f"{inode}.journal")
                    if os.path.exists(link):
                        continue
                    os.link(path, link)
                    if os.stat(link).st_ino != inode:   # a new file by now
                        os.unlink(link)
                        renamed = True
                except FileNotFoundError:
                    renamed = True
        if not renamed:
            break
    size = 0
    links = [(os.stat(p), p) for p in (os.path.join(KEPT, name) for name in os.listdir(KEPT))]
    for st, path in sorted(links, key=lambda x: -x[0].st_mtime_ns):
        if st.st_nlink > 1:
            continue
        with open(path, "rb") as f:
            head = f.read(176)
        if len(head) == 176:
            i, seqnums, last = head[24:40].hex(), head[72:88].hex(), struct.unpack_from("<Q", head, 160)[0]
            if not cursors or not all(passed(i, seqnums, last, c) for c in cursors):
                size += st.st_blocks * 512
                if size <= KEPT_BYTES:
                    continue
        os.unlink(path)


def marker(uid, files, paths):
    """Where the journal ends now, for a unit (of user `uid`) that is quiet:
    `@<cursor of the newest line of all units> <file ids>`. By cursor, not by
    time: journald numbers its lines, whatever the clock does.

    While these files exist, no line the unit writes from now on was deleted.
    journald deletes archived files only, the lowest first number first
    (journal-vacuum.c), so every file begun from now on goes after the newest
    one archived by now. Files begun before and still written to may go
    earlier: the user's own and system.journal must be there themselves.
    `files` are those of `paths` in journal_files(), from before: one begun
    since then is covered by the order. A lost file is a gap already
    (journal()) and is not named here.
    The newest archived one is the witness of the order: named last and
    twice. It must still be journald's; for the others a link of keep() will
    do then. Without a witness a link proves nothing (all_there()).
    Not covered, each only within the time between two runs:
    - a damaged file (`.journal~`) that appears and is deleted again, begun
      after the last keep(): these go by time, not by number, and while there
      is one a sound file may go before the witness, too; so do files of
      different numberings;
    - nothing is archived in the current numbering (a new or emptied journal)
      and the unit has no file with entries: its first file is begun, archived
      and deleted, and the rest stays;
    - a file already known as lost takes a line, is archived and deleted."""
    newest, own = None, [p for p in paths if not only_kept(p)]
    for e in journalctl(own, "--lines=1") if own else ():
        newest = e["__CURSOR"]
    if newest is None:
        raise Problem("the journal is empty")
    archived, keep = [], []
    for i, (path, seqnums, entries, first) in files.items():
        name = os.path.basename(path)
        if not entries:
            continue
        if "@" in name:
            if seqnums == seqnum_id(newest):
                archived.append((first, i))
        elif uid is None or name in ("system.journal", f"user-{uid}.journal"):
            keep.append(i)
    keep = sorted(keep) + ([max(archived)[1]] * 2 if archived else [])
    if not keep:
        raise Problem("journald's files are not where they should be")
    return f"@{newest} {','.join(keep)}"


def all_there(uid, needed, files, line):
    """Whether no line of the unit (of user `uid`) can have been deleted since
    a cursor named the files `needed`. `files`: journal_files() now. `line`:
    the cursor is a marker(), or journald still has its line."""
    def journalds(i):
        return i in files and not only_kept(files[i][0])
    # its own file: no file begun later can be gone, by the order
    if any(journalds(i) and re.match(rf"user-{uid}[.@]", os.path.basename(files[i][0])) for i in needed):
        return True
    if len(needed) > 1 and needed[-1] == needed[-2]:
        return journalds(needed[-1]) and set(needed) <= files.keys()
    return line and all(journalds(i) for i in needed)


def journal(unit, cursor, uids=None):
    """(events after cursor, new cursor, hole) of one unit. The entry of
    `cursor` must still be there, else lines may be missing between the two
    reads; a cursor also names the files a marker() names, as the entry may
    outlive later ones in a file of keep(). One cursor per unit: journald
    rotates each user's file alone. While journald has the user's file, all
    the unit's lines are there, whatever a flood of others pushed out. Not
    covered: lines that went to system.journal instead (journald could not
    open the user's file, or wrote to /run for a while) and were deleted.
    A unit without a line (a quiet one whose lines were all rotated away) is
    normal. When nothing new is there, the new cursor is a marker() taken
    before the read: next time the unit is read from there, and its last
    entry may go once its file was archived.
    A lost file (damaged, or not readable for this user) may have held lines
    of any unit: a gap, once. The cursor ends with the known ones,
    ` ~<file_mark()s>`; without that: none known.
    Not covered: damage inside a file whose header is sound, until journald
    itself notices; journalctl does not tell."""
    at, _, known = cursor.partition(" ~")
    since, _, needed = at.removeprefix("@").partition(" ")
    uid = (uids or {}).get(unit)
    for _ in range(20):
        out, held, last, problem = [], None, None, None
        try:
            before, listed = journal_files()
            paths, lost = openable(listed)
            try:
                if not paths:
                    raise Problem("no journal file can be opened")
                # before the read: a line written meanwhile is behind it
                end = marker(uid, {i: f for i, f in before.items() if f[0] in paths}, paths)
                for e in journalctl(paths, f"_SYSTEMD_UNIT={unit}", f"--cursor={since}" if since else "--lines=1"):
                    last = e["__CURSOR"]
                    if last == since or not cursor:
                        continue
                    ev = parse(e.get("MESSAGE"))
                    if ev:
                        out.append((int(e["__REALTIME_TIMESTAMP"]) / 1e6, ev))
                # the cursor's own line, in a file of journald's
                if since and not at.startswith("@"):
                    own = [p for p in paths if not only_kept(p)]
                    held = next((e["__CURSOR"] for e in journalctl(own, f"_SYSTEMD_UNIT={unit}", f"--cursor={since}")), None)
            except Problem as e:
                problem = e
            files, now = journal_files()
        except FileNotFoundError:
            continue
        except (ValueError, KeyError, TypeError) as e:
            raise Problem(f"a line of {unit} has another shape: {e}") from e
        except OSError as e:
            raise Problem(f"the journal cannot be read: {type(e).__name__}") from e
        # else renamed or deleted meanwhile, or begun, with a line that is
        # older than the new cursor: read again
        if now == listed and {i: f[0] for i, f in files.items()} == {i: f[0] for i, f in before.items()}:
            break
    else:
        raise Problem("journald's files change all the time")
    if problem:
        raise problem
    if needed:
        hole = not all_there(uid, needed.split(","), files, at.startswith("@") or held == since) or seqnum_id(since) != seqnum_id(end[1:])
    else:
        hole = bool(cursor) and held != since
    hole = hole or bool(cursor) and not lost <= set(known.split(","))
    # a link's line of an older numbering would hide the new lines behind it
    new = end if last in (None, since) or seqnum_id(last) != seqnum_id(end[1:]) else f"{last} {end.partition(' ')[2]}"
    return out, new + (f" ~{','.join(sorted(lost))}" if lost else ""), hole


# --- Webtor -------------------------------------------------------------------

class Webtor:
    def __init__(self, cfg, key):
        self.api, self.front, self.host, self.key = cfg["api"], cfg["front"], cfg["publicHost"], key

    def call(self, method, path, ok, body=None, timeout=60):
        u = urllib.parse.urlsplit(self.api)
        c = http.client.HTTPConnection(u.hostname, u.port, timeout=timeout)
        headers = {"Authorization": f"Bearer {self.key}"}
        if body is not None:
            headers["Content-Type"] = "application/json"
        try:
            c.request(method, "/api/v1" + path, None if body is None else json.dumps(body), headers)
            r = c.getresponse()
            data = r.read()
        except (OSError, http.client.HTTPException) as e:
            raise NotYet(f"Webtor does not answer: {type(e).__name__}") from e
        finally:
            c.close()
        if r.status not in ok:
            # 502-504: its front is up, web-ui behind it is not
            raise (NotYet if r.status in (502, 503, 504) else Problem)(f"Webtor answered {r.status} to {method} {path.split('/')[1]}")
        if r.status != 200:
            return r.status, None
        try:
            return r.status, json.loads(data)
        except ValueError as e:
            raise Problem("Webtor's answer is no JSON") from e

    def films(self):
        """{hash: size} of what is completely stored and pledged."""
        # a run comes 40 s before the reaper: time to take films back after it
        _, d = self.call("GET", "/vault", {200}, timeout=15)
        try:
            out = {}
            for p in d["pledges"]:
                if not HASH.fullmatch(p["resource_id"]):
                    raise ValueError("resource id")
                if p["vaulted"] is True and p["funded"] is True and p["expired"] is False and p["frozen"] is False:
                    out[p["resource_id"]] = int(float(p["amount"]) * GIB)
            return out
        except (KeyError, TypeError, ValueError) as e:
            raise Problem(f"Webtor's vault list has another shape: {e}") from e

    def release(self, h):
        """Gives the pledge back (points return, the film expires)."""
        self.call("DELETE", f"/vault/pledges/{h}", {204})
        if self.call("GET", f"/vault/pledges/{h}", {200, 404})[0] != 404:
            raise Problem("a pledge is still there after its removal")

    def pledge(self, h, timeout=15):
        self.call("POST", "/vault/pledges", {201, 409}, {"resource_id": h}, timeout=timeout)

    def videos(self, h):
        """{file_key: size} of the film's video files."""
        out, offset = {}, 0
        while True:
            _, d = self.call("GET", f"/resource/{h}/list?limit=100&offset={offset}", {200}, timeout=15)
            try:
                for i in d["items"]:
                    if i["type"] == "file" and i.get("media_format") == "video" and i["size"] > 0:
                        out[file_key(i["path"])] = int(i["size"])
                offset += len(d["items"])
                if not d["items"] or offset >= d["items_count"]:
                    return out
            except (KeyError, TypeError, ValueError, AttributeError) as e:
                raise Problem("Webtor's file list has another shape") from e

    def canary(self, h, nonce):
        """The first bytes of a stored film the way a player gets them."""
        _, d = self.call("GET", f"/resource/{h}/list?limit=100", {200}, timeout=15)
        try:
            files = [i for i in d["items"] if i["type"] == "file"]
            best = urllib.parse.quote(max(files, key=lambda i: i.get("size") or 0)["id"], safe="")
        except (KeyError, TypeError, ValueError, AttributeError) as e:
            raise Problem("the canary film lists no file") from e
        _, d = self.call("GET", f"/resource/{h}/export/{best}?output=download", {200})
        try:
            link = urllib.parse.urlsplit(d["exports"]["download"]["url"])
        except (KeyError, TypeError) as e:
            raise Problem("Webtor's export has another shape") from e
        f = urllib.parse.urlsplit(self.front)
        sock = None
        try:
            sock = socket.create_connection((f.hostname, f.port), timeout=60)
            if f.scheme == "https":
                sock = ssl.create_default_context().wrap_socket(sock, server_hostname=self.host)
            c = http.client.HTTPConnection(self.host, timeout=60)
            c.sock = sock
            c.request("GET", f"{link.path}?{link.query}&{MARK}={nonce}",
                      headers={"Range": f"bytes=0-{CANARY_BYTES - 1}", "Host": self.host})
            r = c.getresponse()
            n = len(r.read(CANARY_BYTES + 1))
        except (OSError, http.client.HTTPException) as e:
            raise Problem(f"the canary request failed: {type(e).__name__}") from e
        finally:
            if sock:
                sock.close()
        if r.status not in (200, 206) or n == 0:
            raise Problem(f"the canary request got status {r.status}")


# --- the record ---------------------------------------------------------------

def new_state(now):
    return {"version": 1, "started": now, "last_tick": now, "cursors": {}, "clock": 0.0, "last_play": 0.0,
            "proven": 0.0, "held": -1.0, "blind": False, "films": {}, "sessions": {}, "opens": {}, "touched": {}, "leaving": {}, "canaries": {},
            "removed_items": 0, "removed_bytes": 0, "restarts": 0,
            "restarted": None, "gc": {"last": 0, "ok": True, "problem": ""}}


def restart_clocks(st, why, gap=True):
    """The record has a gap: every film counts from now again. Without `gap`
    nothing went wrong, so nothing is reported."""
    log(f"record gap ({why}): the clocks of all {len(st['films'])} films start again")
    for f in st["films"].values():
        f["since"], f["notices"] = st["clock"], []
    # released, not deleted yet: the next tick pledges them again
    for h in doubtful(st):
        st["leaving"][h] |= {"since": st["clock"], "notices": []}
    st["last_play"] = st["clock"]
    st["restarts"] += 1
    if gap:
        st["restarted"] = {"clock": st["clock"], "why": why}


def played(st, h):
    st["last_play"] = st["clock"]
    f = st["films"].get(h)
    if f:
        f["since"], f["notices"], f["played"] = st["clock"], [], True
    x = st["leaving"].get(h)
    if x:
        x["since"], x["notices"] = st["clock"], []


def reaped(x):
    return x["reaps"] >= REAPS


def doubtful(st):
    """Released films that Webtor may not have deleted yet."""
    return [h for h, x in st["leaving"].items() if not reaped(x)]


def count_reaps(st, now):
    """Webtor's reaper surely ran at a full hour only when it answered both
    shortly before and after it. An outage or a clock that jumps proves
    nothing."""
    hour = now - now % 3600
    if st["last_tick"] < hour and now - st["last_tick"] <= CLOSE:
        for x in st["leaving"].values():
            x["reaps"] += hour - x["at"] > REAP_AGE


def at_stake(st):
    return doubtful(st) or any(x["refused"] for x in st["leaving"].values())


def age(st, h):
    """Since its release, by the wall clock, as Webtor's reaper counts."""
    return st["last_tick"] - st["leaving"][h]["at"]


def pledge_all(web, hashes):
    """Yields (hash, error or None). First 15 s for each: one that hangs must
    not cost the others the 40 s before the reaper. Then 60 s for those
    without an answer: a slow Webtor drops the pledge when we hang up."""
    for timeout in (15, 60):
        unanswered = []
        for h in hashes:
            try:
                web.pledge(h, timeout)
            except Problem as e:
                if isinstance(e, NotYet) and timeout == 15:
                    unanswered.append(h)
                else:
                    yield h, e
            else:
                yield h, None
        hashes = unanswered


def take_back(st, web):
    """The record is in doubt: somebody may be playing a film that Webtor's
    reaper is about to delete. Pledge them all again, now or (when Webtor
    refuses) at the next tick, with a new clock."""
    for h in doubtful(st):
        st["leaving"][h] |= {"since": st["clock"], "notices": []}
    for h, error in pledge_all(web, doubtful(st)):
        st["leaving"][h]["refused"] = bool(error)
        if error:
            log(f"could not keep {h}, the record is in doubt after its removal: {error}")
        else:
            log(f"kept {h}: the record is in doubt after its removal")


def check_kept(st):
    """A film that could not be taken back must not wait for the next timer."""
    n = sum(x["refused"] for x in st["leaving"].values())
    if n:
        raise Problem(f"{n} released films could not be taken back yet")


def count_removal(st, h):
    """The journal line and the counters of one removal, once."""
    x = st["leaving"][h]
    if not x["counted"]:
        x["counted"] = True
        st["removed_items"] += 1
        st["removed_bytes"] += x["size"]
        log(f"removed {h} size={x['size']} ({x['size'] / 1e9:.1f} GB), "
            f"not played for {(x['clock'] - x['since']) / DAY:.0f} days")


def feed(st, t, ev):
    """One event into sessions, open requests and clocks."""
    h, clock = ev["hash"], st["clock"]
    if h == "unknown":
        restart_clocks(st, "a film was opened in Nuvio, and Webtor did not say which")
        return
    if ev["mark"]:
        seen = st["canaries"].setdefault(ev["mark"], [])
        # an end counts only as a viewer's request with its bytes
        if ev["kind"] == "start" and ev["viewer"] or ev["kind"] == "end" and ev["viewer"] and ev["bytes"] > 0:
            seen.append(ev["kind"])
        return
    # in use: a viewer's request, a dub job that still needs the film, or a
    # big read by a machine; not the small probes of Webtor's own services
    if ev["viewer"] or ev["kind"] == "need" or ev["bytes"] >= PLAY_BYTES:
        st["touched"][h] = clock
    if ev["kind"] == "need":
        return
    if ev["kind"] == "open":
        # for another torrent it says nothing: last_play stays
        if h in st["films"] or h in st["leaving"]:
            played(st, h)
        return
    if ev["kind"] == "start":
        st["opens"].setdefault(h, []).append({"t": t, "clock": clock, "viewer": ev["viewer"]})
        return
    begin = t - ev["seconds"]
    if ev["kind"] == "end":
        o = st["opens"].get(h, [])
        if o:
            o.remove(min(o, key=lambda x: abs(x["t"] - begin)))
        if not o:
            st["opens"].pop(h, None)
    if not ev["viewer"]:
        return
    s = st["sessions"].get(h)
    if s is None or begin - s["end"] > SESSION_GAP:
        # an earlier one that judge_small() has not seen yet stays with it
        before = s["before"] + [s["files"]] if s and s["new"] else []
        s = st["sessions"][h] = {"start": begin, "end": t, "bytes": 0, "clock": clock, "files": {}, "new": True, "before": before}
    s["start"], s["end"], s["clock"] = min(s["start"], begin), max(s["end"], t), clock
    s["bytes"] += ev["bytes"]
    s["files"][ev["file"]] = s["files"].get(ev["file"], 0) + ev["bytes"]
    s["new"] = True
    if ev["of"] and s["files"][ev["file"]] >= PLAY_SHARE * ev["of"]:
        played(st, h)
    if s["bytes"] >= PLAY_BYTES_ALONE or s["bytes"] >= PLAY_BYTES and s["end"] - s["start"] >= PLAY_SECONDS:
        played(st, h)


def judge_small(st, web, films):
    """Sittings too short or small for feed(): most of a small file fetched
    at once is a playback too. In doubt it was one."""
    hangs = None
    for h, s in st["sessions"].items():
        new, s["new"] = s["new"], False
        sittings, s["before"] = s["before"] + [s["files"]], []
        if not new or h not in films and h not in st["leaving"]:
            continue
        x = st["films"].get(h) or st["leaving"].get(h)
        if x and x["since"] >= s["clock"]:
            continue    # counted already
        try:
            if hangs:       # one wait, not one for each: the next run is due
                raise hangs
            sizes = web.videos(h)
        except Problem as e:
            hangs = e if isinstance(e, NotYet) else None
            log(f"{h} counts as played, its file sizes are unknown: {e}")
            played(st, h)
            continue
        # a file that is not in the list: judged as the smallest video
        least = min(sizes.values(), default=0)
        if any(n > 0 and n >= PLAY_SHARE * sizes.get(k, least) for f in sittings for k, n in f.items() if not k.startswith("dub ")):
            played(st, h)


def read_or_take_back(st, units, web, read):
    try:
        read_record(st, units, read)
    except Exception:
        take_back(st, web)
        raise


def read_record(st, units, read=journal):
    # all units are read before anything changes: a read that fails must not
    # leave another unit's cursor behind its unused events
    got = [(unit, *read(unit, st["cursors"].get(unit, ""))) for unit in units]
    events = []
    begun = bool(st["cursors"])
    lost = [unit for unit, _, _, hole in got if hole]
    if lost:
        restart_clocks(st, f"the journal may have lost lines of {', '.join(lost)} that were not read yet")
    for unit, new, cursor, _ in got:
        if not lost and begun and unit not in st["cursors"]:
            restart_clocks(st, f"{unit} is new to the record, what it saw before is unknown", gap=False)
        events += new
    for t, ev in sorted(events, key=lambda x: x[0]):
        feed(st, t, ev)
    # last: after an error in between the same lines are read again
    for unit, _, cursor, _ in got:
        st["cursors"][unit] = cursor


def uncount_removal(st, h):
    x = st["leaving"].pop(h, None)
    if x and x["counted"]:
        st["removed_items"] -= 1
        st["removed_bytes"] -= x["size"]


def keep_wanted(st, web, films):
    """Released films that were opened again before Webtor's reaper took them
    are pledged again, with their old clock unless really played. `films`: the
    vault's, those kept are added."""
    wanted = []
    for h, x in list(st["leaving"].items()):
        if h in films:
            continue
        count_removal(st, h)
        # by now probably deleted: only a playback stores it again
        late = reaped(x)
        playing = any(o["viewer"] for o in st["opens"].get(h, []))
        if x["since"] >= x["clock"] or playing or x["refused"] or not late and st["touched"].get(h, -1) >= x["clock"]:
            wanted.append(h)
        elif late and age(st, h) >= LEAVING:
            del st["leaving"][h]
    for h, error in pledge_all(web, wanted):
        x = st["leaving"][h]
        if error:
            x["refused"] = True     # tried again until the reaper took it
            log(f"could not keep {h}, opened again after its removal: {error}")
            if reaped(x) and age(st, h) >= LEAVING:
                del st["leaving"][h]
            continue
        log(f"kept {h}: opened again after its removal")
        films[h] = x["size"]
        st["films"][h] = {"since": x["since"], "notices": x["notices"], "played": False, "size": x["size"]}
        uncount_removal(st, h)


def tick(st, units, web, now, read=journal):
    """Advance the clock, take in the record, follow the vault's content."""
    try:
        films = web.films()
    except Problem:
        take_back(st, web)
        raise
    if not 0 <= now - st["last_tick"] <= OUTAGE:
        for x in st["leaving"].values():
            x["looked"] = False
    count_reaps(st, now)
    st["clock"] += min(max(now - st["last_tick"], 0), MAX_STEP)
    st["last_tick"] = now
    clock = st["clock"]
    overdue = [h for h in doubtful(st) if h not in films and age(st, h) >= OVERDUE and not st["leaving"][h]["looked"]]
    for h in overdue:
        # too late for last_look(): the reaper could come first
        log(f"{h}: the record was not tested in time before its deletion")
        st["leaving"][h] |= {"since": clock, "notices": []}
    if overdue:
        keep_wanted(st, web, films)
    read_or_take_back(st, units, web, read)
    # before judge_small(), which may wait minutes for Webtor's file lists
    keep_wanted(st, web, films)
    judge_small(st, web, films)
    # a request without an end line (Webtor was killed): count it as played
    for h, o in list(st["opens"].items()):
        old = [x for x in o if clock - x["clock"] >= QUIET]
        if any(x["viewer"] for x in old):
            played(st, h)
        st["opens"][h] = [x for x in o if x not in old]
        if not st["opens"][h]:
            del st["opens"][h]
    st["sessions"] = {h: s for h, s in st["sessions"].items() if clock - s["clock"] < DAY}
    st["touched"] = {h: c for h, c in st["touched"].items() if clock - c < 2 * DAY}
    st["canaries"] = {}
    keep_wanted(st, web, films)
    for h, size in films.items():
        f = st["films"].setdefault(h, {"since": clock, "notices": [], "played": False})
        f["size"] = size
        x = st["leaving"].get(h)
        if x:
            x["refused"] = False
            # a release without an answer may still take effect
            if x["counted"] or age(st, h) >= CLOSE:
                uncount_removal(st, h)
    st["films"] = {h: f for h, f in st["films"].items() if h in films}


# --- the decision -------------------------------------------------------------

def idle(st, h):
    return st["clock"] - st["films"][h]["since"]


def busy(st, h):
    return bool(st["opens"].get(h)) or st["clock"] - st["touched"].get(h, -QUIET) < QUIET


def due(st, days):
    """Unplayed long enough, longest first."""
    d = [h for h in st["films"] if idle(st, h) >= days * DAY]
    return sorted(d, key=lambda h: -idle(st, h))


def announce(st, days):
    """Lists the films due within NOTICE_DAYS, once a day each."""
    for h, f in st["films"].items():
        if idle(st, h) >= (days - NOTICE_DAYS) * DAY and (not f["notices"] or st["clock"] - f["notices"][-1] >= DAY / 2):
            f["notices"].append(st["clock"])


def choose(st, days):
    """The films to remove now. A film goes only after NOTICE_DAYS earlier
    runs saw it coming: a clock grows a day per day. When half the vault is
    due (a kind of playback the record misses, a lower `days`, or really
    nobody watching) the runs stop and alert for NOTICE_DAYS; without a fix
    or a playback the films then go, MAX_SHARE a run."""
    d = due(st, days)
    if d and st["clock"] - st["last_play"] >= days * DAY:
        raise Problem(f"no playback of anything was recorded for {days} days")
    if len(d) < max(MIN_BATCH, HOLD_SHARE * len(st["films"])):
        st["held"] = -1.0
    else:
        if st["held"] < 0:
            st["held"] = st["clock"]
        if st["clock"] - st["held"] < (NOTICE_DAYS - 0.5) * DAY:
            raise Problem(f"{len(d)} of {len(st['films'])} films are due at once; they go after {NOTICE_DAYS} days' notice")
    known = [h for h in d if len(st["films"][h]["notices"]) >= NOTICE_DAYS]
    limit = max(MIN_BATCH, int(MAX_SHARE * len(st["films"])))
    return [h for h in known if not busy(st, h)][:limit]


def check_canary(st, units, web, read, wait=120):
    """The record must show a request made now, or it is blind. Plays it
    missed meanwhile are unknown: once it sees again, the clocks restart."""
    h = min(st["films"], key=lambda x: (idle(st, x), x)) if st["films"] else doubtful(st)[0]
    nonce = secrets.token_hex(8)
    web.canary(h, nonce)
    end = time.monotonic() + wait
    while True:
        # asked before the read: a slow pledge must not cost the last one
        last = time.monotonic() >= end
        read_record(st, units, read)
        # what the test itself reads counts now: the reaper may be near
        keep_wanted(st, web, dict.fromkeys(st["films"]))
        if {"start", "end"} <= set(st["canaries"].get(nonce, [])):
            break
        if last:
            raise Blind("a test request did not show up in the playback record")
        time.sleep(1)
    unproven = st["clock"] - st["proven"] > CANARY_DAYS * DAY
    if st["blind"] or unproven:
        restart_clocks(st, "it did not show a test request" if st["blind"] else "it went unproven for days")
    st["blind"], st["proven"] = False, st["clock"]


def prove(st, units, web, read=journal, wait=120, patience=300):
    """Tests the record; in doubt released films are taken back."""
    def attempt():
        nonlocal taken
        try:
            check_canary(st, units, web, read, wait)
        except Exception:
            # at the first failure: the reaper may come before the last try
            if not taken:
                take_back(st, web)
                taken = not any(st["leaving"][h]["refused"] for h in doubtful(st))
            raise

    taken = False
    if st["films"] or doubtful(st):
        try:
            patiently(attempt, patience)
        except Exception as e:
            st["blind"] = st["blind"] or isinstance(e, Blind)
            raise
        for h in doubtful(st):
            x = st["leaving"][h]
            x["looked"] = x["looked"] or age(st, h) >= LAST_LOOK
        # check_canary() may have started the clocks again
        keep_wanted(st, web, dict.fromkeys(st["films"]))
    else:
        st["blind"], st["proven"] = False, st["clock"]


def last_look(st):
    """A released film is about to be deleted and the record was not tested
    since shortly before."""
    return any(age(st, h) >= LAST_LOOK and not st["leaving"][h]["looked"]
               for h in doubtful(st))


def collect(st, units, web, days, save, read=journal, wait=120, patience=300):
    prove(st, units, web, read, wait, patience)
    if st["restarted"] and st["clock"] - st["restarted"]["clock"] < PROBLEM_SECONDS:
        raise Problem(f"the record had a gap: {st['restarted']['why']}")
    try:
        chosen = choose(st, days)
    finally:
        announce(st, days)
    for h in chosen:
        read_or_take_back(st, units, web, read)
        keep_wanted(st, web, dict.fromkeys(st["films"]))
        if busy(st, h) or idle(st, h) < days * DAY:
            log(f"skipped {h}: in use")
            continue
        f = st["films"][h]
        # written first: after a crash or a lost answer the next tick sees
        # whether the pledge is gone
        # (the clock may have been set since the tick: the time is asked anew)
        st["leaving"][h] = {"at": time.time(), "clock": st["clock"], "size": f["size"], "since": f["since"],
                            "notices": f["notices"], "counted": False, "refused": False, "looked": False, "reaps": 0}
        save(st)
        web.release(h)
        del st["films"][h]
        count_removal(st, h)
        save(st)
    left = len(due(st, days))
    log(f"done: {len(st['films'])} films kept, {left} of them due and waiting for a later run")


def metrics(st, days, failed=False):
    f = st["films"]
    problem = failed or st["gc"]["problem"] or st["blind"] or any(x["refused"] for x in st["leaving"].values())
    rows = [
        ("items", "gauge", len(f)),
        ("bytes", "gauge", sum(x["size"] for x in f.values())),
        ("due_items", "gauge", len(due(st, days))),
        ("oldest_unwatched_seconds", "gauge", int(max((idle(st, h) for h in f), default=0))),
        ("unwatched_limit_seconds", "gauge", days * DAY),
        ("removed_items", "gauge", st["removed_items"]),
        ("removed_bytes", "gauge", st["removed_bytes"]),
        ("record_restarts_total", "counter", st["restarts"]),
        ("track_last_success_timestamp_seconds", "gauge", int(st["last_tick"])),
        ("last_run_timestamp_seconds", "gauge", int(st["gc"]["last"] or st["started"])),
        ("ok", "gauge", 0 if problem else 1),
    ]
    out = []
    for name, kind, value in rows:
        out += [f"# TYPE webtor_vault_gc_{name} {kind}", f"webtor_vault_gc_{name} {value}"]
    return "\n".join(out) + "\n"


# --- files --------------------------------------------------------------------

def write(path, text, mode):
    tmp = path + ".tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
    with os.fdopen(fd, "w") as f:
        os.fchmod(f.fileno(), mode)    # whatever the umask
        f.write(text)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)


def recover(path, now, why):
    """A new record after a lost one. Films released before are in a file of
    their own, so that they can be pledged again."""
    st = new_state(now)
    try:
        with open(path + ".leaving") as f:
            for h, size in json.load(f).items():
                if HASH.fullmatch(h):
                    st["leaving"][h] = {"at": now, "clock": 0.0, "size": int(size), "since": 0.0, "notices": [],
                                        "counted": True, "refused": False, "looked": False, "reaps": 0}
    except (OSError, ValueError, TypeError, AttributeError) as e:
        log(f"no list of released films: {type(e).__name__}")
    st["removed_items"] = len(st["leaving"])
    st["removed_bytes"] = sum(x["size"] for x in st["leaving"].values())
    restart_clocks(st, why)
    return st


def load(path, now):
    try:
        with open(path) as f:
            st = json.load(f)
        blank = new_state(now)
        if st["version"] != 1 or any(type(st[k]) is not type(v) for k, v in blank.items()
                                     if k not in ("restarted", "started", "last_tick", "clock", "last_play", "proven", "held")):
            raise ValueError("shape")
        for k in ("started", "last_tick", "clock", "last_play", "proven", "held"):
            st[k] = float(st[k])
        for x in st["films"].values():
            x["since"], x["size"] = float(x["since"]), int(x["size"])
            x["notices"] = [float(n) for n in x["notices"]]
            if x["since"] < 0:
                raise ValueError("since")
        for x in st["sessions"].values():
            # written before 2026-12-28: no files
            x.setdefault("files", {})
            x.setdefault("new", False)
            x.setdefault("before", [])
        for x in st["leaving"].values():
            x["reaps"] = int(x.get("reaps", 0))     # none before 2026-12-29
            for k in ("at", "clock", "since", "size"):
                x[k] = float(x[k]) if k != "size" else int(x[k])
            if not all(type(x[k]) is bool for k in ("counted", "refused", "looked")) or type(x["notices"]) is not list:
                raise ValueError("leaving")
        return st
    except FileNotFoundError:
        if os.path.exists(path + ".begun"):
            return recover(path, now, "its file was missing")
        log("no record yet: every film counts from now")
        return new_state(now)
    except (ValueError, KeyError, TypeError, AttributeError) as e:
        os.replace(path, path + ".bad")
        log(f"the record was unreadable ({type(e).__name__}), kept as {path}.bad")
        return recover(path, now, "its file was unreadable")


@contextlib.contextmanager
def locked(path):
    with open(path, "w") as f:
        for _ in range(600):
            try:
                fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                time.sleep(1)
        else:
            log("another run holds the lock for 10 min")
            raise SystemExit(TRY_AGAIN)
        yield


def patiently(what, seconds=300):
    """Webtor restarts within seconds (a deploy): try for `seconds`."""
    end = time.monotonic() + seconds
    while True:
        try:
            return what()
        except Problem:
            if time.monotonic() >= end:
                raise
            time.sleep(1)


def uptime():
    return time.clock_gettime(time.CLOCK_BOOTTIME)


def track_step(step, grace, patience=RESTART_SECONDS):
    """One tick of `track`; False: not now, the host booted less than `grace`
    seconds ago and Webtor does not answer yet. Nothing is recorded then: the
    clocks and the cursors stay, so the next tick reads from the same place
    and sees a gap, and no success is reported, so the alerts still come.
    Later Webtor may be restarting: try again for `patience` seconds, then
    the same is a failure."""
    try:
        step()
        return True
    except NotYet as e:
        # no waiting while the host boots: a queued job keeps it "starting"
        if uptime() < grace:
            log(f"not tracked yet, the host has just booted: {e}")
            return False
    # the whole step: each try also takes released films back, and Webtor's
    # reaper may be seconds away
    patiently(step, patience)
    return True


def dry_run(st, web, days, now):
    films = web.films()
    for h, size in films.items():
        st["films"].setdefault(h, {"since": st["clock"], "notices": [], "played": False})["size"] = size
    st["films"] = {h: f for h, f in st["films"].items() if h in films}
    d = due(st, days)
    log(f"{len(films)} films, {sum(films.values()) / 1e9:.1f} GB; due today: {len(d)}, "
        f"{sum(films[h] for h in d) / 1e9:.1f} GB (at most {max(MIN_BATCH, int(MAX_SHARE * len(films)))} a run)")
    dates = {}
    for h in films:
        day = time.strftime("%Y-%m-%d", time.localtime(now + max(days * DAY - idle(st, h), 0)))
        dates.setdefault(day, []).append(films[h])
    for day, sizes in sorted(dates.items()):
        log(f"  due {day}: {len(sizes)} films, {sum(sizes) / 1e9:.1f} GB")


def main(argv):
    if len(argv) != 2 or argv[1] not in ("keep", "track", "gc", "dry-run"):
        raise SystemExit("usage: webtor-vault-gc keep|track|gc|dry-run")
    with open(os.environ["VAULT_GC_CONFIG"]) as f:
        cfg = json.load(f)
    if argv[1] == "keep":
        try:
            with open(os.path.join(cfg["stateDir"], "state.json")) as f:
                cursors = json.load(f)["cursors"]
        except FileNotFoundError:
            cursors = {}        # nothing is known to be read
        except (OSError, ValueError, KeyError, TypeError) as e:
            log(f"the record cannot be read, every link stays: {type(e).__name__}")
            cursors = {}
        return keep(cfg["uids"], cursors)
    with open(os.path.join(os.environ["CREDENTIALS_DIRECTORY"], "key")) as f:
        web = Webtor(cfg, f.read().strip())
    days, units = cfg["days"], cfg["units"]
    read = functools.partial(journal, uids=cfg["uids"])
    path = os.path.join(cfg["stateDir"], "state.json")
    if argv[1] == "dry-run":
        now = time.time()
        st = new_state(now)
        if os.path.exists(path):
            with open(path) as f:
                st = json.load(f)
        return dry_run(st, web, days, now)
    with locked(os.path.join(cfg["stateDir"], "lock")):
        st = load(path, time.time())

        def save(s):
            write(path + ".leaving", json.dumps({h: x["size"] for h, x in s["leaving"].items()}), 0o600)
            write(path, json.dumps(s), 0o600)
            # tells a lost record from a first start
            open(path + ".begun", "a").close()

        def step():
            # on a copy: a failed step leaves the record as it was
            nonlocal st
            new = json.loads(json.dumps(st))
            tick(new, units, web, time.time(), read)
            save(new)
            st = new
            check_kept(st)
        if argv[1] == "track":
            # a problem fails the unit. With a released film that may still be
            # deleted, systemd tries again at once, also while the host boots
            try:
                if not track_step(step, float(os.environ["VAULT_GC_BOOT_GRACE"])):
                    if at_stake(st):
                        raise SystemExit(TRY_AGAIN)
                    return None
                if last_look(st):
                    try:
                        prove(st, units, web, read, patience=60)
                    finally:
                        save(st)
                    check_kept(st)
            except Exception as e:
                if not isinstance(e, Problem):
                    traceback.print_exc()
                log(f"not tracked: {type(e).__name__}: {e}")
                if not at_stake(st):
                    raise SystemExit(1) from e
                with contextlib.suppress(OSError):
                    write(cfg["metrics"], metrics(st, days, failed=True), 0o644)
                raise SystemExit(TRY_AGAIN) from e
            write(cfg["metrics"], metrics(st, days), 0o644)
            return None
        problem = ""
        try:
            patiently(step)
            collect(st, units, web, days, save, read)
        except Problem as e:
            problem = str(e)
            log(f"nothing more removed: {problem}")
        except Exception:
            save(st)        # which films to take back; `track` starts now
            raise
        st["gc"] = {"last": time.time(), "ok": not problem, "problem": problem}
        save(st)
        if problem and at_stake(st) or any(x["refused"] for x in st["leaving"].values()):
            try:
                patiently(step)
            except Problem as e:
                log(str(e))
                raise SystemExit(TRY_AGAIN) from e      # starts `track`
    return None


if __name__ == "__main__":
    main(sys.argv)
