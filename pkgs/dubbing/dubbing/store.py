"""The job store (sqlite, one file in the state dir).

jobs:     one per (infohash, content id, language); `stage` walks
          STAGES; `paused`/`priority` steer the scheduler.
tasks:    GPU work for the worker on vit: whole-film kinds first, then one
          `voice` task per chunk; leased with an expiry, so a worker that
          dies gives its task back (resumable).
chunks:   the voice plan (start, end) and each chunk's state.
segments: the HLS segments of the dub track in order (appended chunk by
          chunk; the playlist is rendered from here on every request).
markers:  issues a listener marked on a job's player (time on the job's
          timeline, type, comment); docs/ai-dubbing.md, "Markers".
A job's `variant` tells jobs of the same file and language apart: '' for
the whole film, 'clip:<start>-<end>' for a section (meta `clip`).
"""
import json
import logging
import os
import sqlite3
import threading
import time

log = logging.getLogger("dubd")

STAGES = ["queued", "fetch", "prepare", "separate", "transcribe", "translate", "plan", "voice", "done"]
GPU_WHOLE_FILM = ["separate", "transcribe", "translate"]

SCHEMA = """
CREATE TABLE IF NOT EXISTS jobs (
  id INTEGER PRIMARY KEY AUTOINCREMENT,   -- never reused: HLS URLs are cached
  infohash TEXT NOT NULL, content TEXT NOT NULL, lang TEXT NOT NULL,
  title TEXT NOT NULL DEFAULT '',
  variant TEXT NOT NULL DEFAULT '',
  stage TEXT NOT NULL DEFAULT 'queued',
  state TEXT NOT NULL DEFAULT 'active',      -- active | paused | failed | done
  priority INTEGER NOT NULL DEFAULT 0,
  error TEXT,
  duration REAL, dubbed_until REAL NOT NULL DEFAULT 0,
  fetch_bytes INTEGER NOT NULL DEFAULT 0, fetch_total INTEGER,
  stage_progress REAL NOT NULL DEFAULT 0, stage_started REAL,
  meta TEXT NOT NULL DEFAULT '{}',
  created REAL NOT NULL, updated REAL NOT NULL,
  UNIQUE (infohash, content, lang, variant)
);
CREATE TABLE IF NOT EXISTS tasks (
  id INTEGER PRIMARY KEY AUTOINCREMENT,   -- never reused: a stale worker cannot act on a new task
  job INTEGER NOT NULL REFERENCES jobs(id) ON DELETE CASCADE,
  kind TEXT NOT NULL, chunk INTEGER,
  state TEXT NOT NULL DEFAULT 'pending',     -- pending | leased | done | failed
  lease_until REAL, attempts INTEGER NOT NULL DEFAULT 0,
  progress REAL NOT NULL DEFAULT 0, message TEXT, error TEXT,
  UNIQUE (job, kind, chunk)
);
CREATE TABLE IF NOT EXISTS chunks (
  job INTEGER NOT NULL REFERENCES jobs(id) ON DELETE CASCADE,
  idx INTEGER NOT NULL, start REAL NOT NULL, end REAL NOT NULL,
  state TEXT NOT NULL DEFAULT 'pending',     -- pending | voiced | mixed
  PRIMARY KEY (job, idx)
);
CREATE TABLE IF NOT EXISTS segments (
  job INTEGER NOT NULL REFERENCES jobs(id) ON DELETE CASCADE,
  seq INTEGER NOT NULL, chunk INTEGER NOT NULL,
  dur REAL NOT NULL, uri TEXT NOT NULL, map TEXT,
  PRIMARY KEY (job, seq)
);
CREATE TABLE IF NOT EXISTS markers (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  job INTEGER NOT NULL REFERENCES jobs(id) ON DELETE CASCADE,
  t REAL NOT NULL, type TEXT NOT NULL, comment TEXT NOT NULL DEFAULT '',
  created REAL NOT NULL
);
CREATE INDEX IF NOT EXISTS markers_job ON markers (job, t);
"""

MARKER_TYPES = ["missing voice", "accent", "tone", "timing", "translation", "other"]
MAX_MARKERS = 5000   # per job

MAX_ATTEMPTS = 3


class DB:
    def __init__(self, path):
        self.path = path
        self.lock = threading.RLock()
        self.c = sqlite3.connect(path, check_same_thread=False, isolation_level=None)
        self.c.row_factory = sqlite3.Row
        self.c.execute("PRAGMA journal_mode=WAL")
        self.migrate_variant()
        self.c.execute("PRAGMA foreign_keys=ON")
        self.c.executescript(SCHEMA)
        # what the worker reported for a task (its stage's pipeline version,
        # the voice recipe) and, per chunk, what its mixed dub was made with
        self.add_column("tasks", "result", "TEXT")
        self.add_column("chunks", "made_with", "TEXT")

    def add_column(self, table, col, decl):
        """Stores from before a column existed: ALTER TABLE ADD (names are
        constants of this module)."""
        if col not in [r[1] for r in self.c.execute(f"PRAGMA table_info({table})")]:
            self.c.execute(f"ALTER TABLE {table} ADD COLUMN {col} {decl}")

    def migrate_variant(self):
        """Stores from before clip jobs: jobs gets the `variant` column and
        the uniqueness over it. SQLite cannot change a table's UNIQUE in
        place, so the table is rebuilt (its documented 12-step way, foreign
        keys off) in one transaction; ids and the AUTOINCREMENT high-water
        mark are kept (job ids are never reused: HLS URLs are cached)."""
        cols = [r[1] for r in self.c.execute("PRAGMA table_info(jobs)")]
        if not cols or "variant" in cols:
            return
        # a copy of the store as it was, next to it (cheap: a few MB)
        backup = self.path + ".pre-variant"
        if not os.path.exists(backup):
            self.c.execute("VACUUM INTO ?", (backup,))

        def orphans():   # rows pointing at no job (only new ones fail the migration)
            return {tuple(r) for r in self.c.execute("PRAGMA foreign_key_check") if r[2] == "jobs"}
        before = orphans()
        self.c.execute("PRAGMA foreign_keys=OFF")
        self.c.execute("BEGIN IMMEDIATE")
        try:
            seq = self.c.execute("SELECT seq FROM sqlite_sequence WHERE name='jobs'").fetchone()
            new = SCHEMA.split("CREATE TABLE IF NOT EXISTS jobs (", 1)[1].split(");", 1)[0]
            self.c.execute("CREATE TABLE jobs_new (" + new + ")")
            keep = ", ".join(cols)
            self.c.execute(f"INSERT INTO jobs_new ({keep}) SELECT {keep} FROM jobs")
            self.c.execute("DROP TABLE jobs")
            self.c.execute("ALTER TABLE jobs_new RENAME TO jobs")
            if seq:
                self.c.execute("UPDATE sqlite_sequence SET seq=MAX(seq, ?) WHERE name='jobs'", (seq[0],))
            bad = sorted(orphans() - before)
            if bad:
                raise RuntimeError(f"foreign keys broken by the jobs migration: {bad[:3]}")
            self.c.execute("COMMIT")
        except BaseException:
            self.c.execute("ROLLBACK")
            raise

    def q(self, sql, *args):
        with self.lock:
            return self.c.execute(sql, args).fetchall()

    def one(self, sql, *args):
        r = self.q(sql, *args)
        return r[0] if r else None

    def tx(self):
        return _Tx(self)

    # -- jobs
    def create_job(self, infohash, content, lang, title, variant="", meta=None):
        now = time.time()
        with self.tx():
            r = self.one("SELECT id FROM jobs WHERE infohash=? AND content=? AND lang=? AND variant=?",
                         infohash, content, lang, variant)
            if r:
                return r["id"], False
            self.q("INSERT INTO jobs (infohash, content, lang, title, variant, meta, created, updated) VALUES (?,?,?,?,?,?,?,?)",
                   infohash, content, lang, title, variant, json.dumps(meta or {}), now, now)
            return self.one("SELECT last_insert_rowid() AS id")["id"], True

    def job(self, jid):
        return self.one("SELECT * FROM jobs WHERE id=?", jid)

    def jobs(self):
        return self.q("SELECT * FROM jobs ORDER BY state='done', priority DESC, id")

    def set(self, jid, **kw):
        kw["updated"] = time.time()
        cols = ", ".join(f"{k}=?" for k in kw)
        self.q(f"UPDATE jobs SET {cols} WHERE id=?", *kw.values(), jid)

    def advance(self, jid, stage):
        self.set(jid, stage=stage, stage_progress=0.0, stage_started=time.time())

    def meta(self, jid):
        return json.loads(self.job(jid)["meta"])

    def set_meta(self, jid, **kw):
        with self.tx():
            m = self.meta(jid)
            m.update(kw)
            self.set(jid, meta=json.dumps(m))

    # -- tasks
    def add_task(self, jid, kind, chunk=None):
        self.q("INSERT OR IGNORE INTO tasks (job, kind, chunk) VALUES (?,?,?)", jid, kind, chunk)

    def task(self, tid):
        return self.one("SELECT * FROM tasks WHERE id=?", tid)

    def task_of(self, jid, kind, chunk=None):
        return self.one("SELECT * FROM tasks WHERE job=? AND kind=? AND chunk IS ?", jid, kind, chunk)

    def expire_leases(self):
        """A lease the worker stopped renewing goes back to the queue; one
        that keeps expiring (worker crashing on it) fails like an error."""
        now = time.time()
        self.q("UPDATE tasks SET state='failed', error='lease expired too often', lease_until=NULL "
               "WHERE state='leased' AND lease_until < ? AND attempts >= ?", now, MAX_ATTEMPTS + 2)
        self.q("UPDATE tasks SET state='pending', message='lease expired' WHERE state='leased' AND lease_until < ?", now)

    def lease(self, kinds, lease_s):
        """The next task: active jobs by priority then age; within a job
        whole-film kinds first, voice chunks front to back."""
        with self.tx():
            self.expire_leases()
            ph = ",".join("?" * len(kinds))
            r = self.one(f"""SELECT t.* FROM tasks t JOIN jobs j ON j.id=t.job
                WHERE t.state='pending' AND j.state='active' AND t.kind IN ({ph})
                ORDER BY j.priority DESC, j.id, t.chunk IS NOT NULL, t.chunk, t.id LIMIT 1""", *kinds)
            if not r:
                return None
            self.q("UPDATE tasks SET state='leased', lease_until=?, attempts=attempts+1, progress=0, message=NULL WHERE id=?",
                   time.time() + lease_s, r["id"])
            return self.task(r["id"])

    def renew(self, tid, lease_s, progress=None, message=None):
        self.q("UPDATE tasks SET lease_until=?, progress=COALESCE(?, progress), message=COALESCE(?, message) "
               "WHERE id=? AND state='leased'", time.time() + lease_s, progress, message, tid)

    def finish_task(self, tid, result=None):
        self.q("UPDATE tasks SET state='done', progress=1, lease_until=NULL, result=? WHERE id=?",
               json.dumps(result) if result else None, tid)

    def fail_task(self, tid, error):
        t = self.task(tid)
        state = "failed" if t["attempts"] >= MAX_ATTEMPTS else "pending"
        self.q("UPDATE tasks SET state=?, error=?, lease_until=NULL WHERE id=?", state, error[:2000], tid)
        return state

    def release_job_tasks(self, jid):
        self.q("UPDATE tasks SET state='pending', lease_until=NULL, attempts=MAX(attempts-1,0) WHERE job=? AND state='leased'", jid)

    # -- chunks and segments
    def set_chunks(self, jid, bounds):
        with self.tx():
            self.q("DELETE FROM chunks WHERE job=?", jid)
            for i, (s, e) in enumerate(bounds):
                self.q("INSERT INTO chunks (job, idx, start, end) VALUES (?,?,?,?)", jid, i, s, e)

    def chunks(self, jid):
        return self.q("SELECT * FROM chunks WHERE job=? ORDER BY idx", jid)

    def append_segments(self, jid, chunk, entries, until):
        with self.tx():
            n = self.one("SELECT COALESCE(MAX(seq)+1, 0) AS n FROM segments WHERE job=?", jid)["n"]
            for i, (d, uri, mp) in enumerate(entries):
                self.q("INSERT INTO segments (job, seq, chunk, dur, uri, map) VALUES (?,?,?,?,?,?)", jid, n + i, chunk, d, uri, mp)
            self.q("UPDATE chunks SET state='mixed' WHERE job=? AND idx=?", jid, chunk)
            self.set(jid, dubbed_until=until)

    def replace_chunk(self, jid, chunk, entries, until, made_with=None):
        """A chunk mixed again (a re-dub): its segments replace the old ones
        in place, the playlist stays in film order (seq renumbered); the rest
        of the old dub keeps playing. The dubbed range never shrinks.
        Returns the (uri, map) of the replaced segments."""
        with self.tx():
            rows = self.q("SELECT chunk, dur, uri, map FROM segments WHERE job=? ORDER BY seq", jid)
            old = [(r["uri"], r["map"]) for r in rows if r["chunk"] == chunk]
            if old and len(old) != len(entries):
                # a live player's media sequence numbers shift after this chunk
                # (same cuts and encoder give the same count; never seen)
                log.warning("job %s chunk %s: re-mixed into %d segments, was %d", jid, chunk, len(entries), len(old))
            keep = [(r["chunk"], r["dur"], r["uri"], r["map"]) for r in rows if r["chunk"] != chunk]
            new = sorted(keep + [(chunk, d, uri, mp) for d, uri, mp in entries], key=lambda r: r[0])
            self.q("DELETE FROM segments WHERE job=?", jid)
            for seq, (c, d, uri, mp) in enumerate(new):
                self.q("INSERT INTO segments (job, seq, chunk, dur, uri, map) VALUES (?,?,?,?,?,?)", jid, seq, c, d, uri, mp)
            self.q("UPDATE chunks SET state='mixed', made_with=? WHERE job=? AND idx=?",
                   json.dumps(made_with) if made_with else None, jid, chunk)
            cur = self.job(jid)["dubbed_until"]
            self.set(jid, dubbed_until=max(cur, until))
            return old

    def drop_dub(self, jid):
        """The dub track's rows (its files are swept when the job is done).
        dubbed_until stays: the video and original playlists never shrink
        under a player (EVENT playlists only grow)."""
        self.q("DELETE FROM segments WHERE job=?", jid)

    def redub(self, jid, kinds, stage, meta_update):
        """dubd.Dubd.redub's store side, one transaction: the redone kinds'
        tasks deleted (a worker holding one gets 410: task ids are never
        reused), failed ones of the other kinds retried, every chunk back to
        pending (bounds, segments and made_with kept: the old dub plays on),
        the job active at `stage`, `meta_update` merged into its meta."""
        with self.tx():
            ph = ",".join("?" * len(kinds))
            self.q(f"DELETE FROM tasks WHERE job=? AND kind IN ({ph})", jid, *kinds)
            self.q("UPDATE tasks SET state='pending', attempts=0, error=NULL WHERE job=? AND state='failed'", jid)
            self.q("UPDATE chunks SET state='pending' WHERE job=?", jid)
            m = self.meta(jid)
            m.update(meta_update)
            self.set(jid, stage=stage, state="active", error=None, stage_progress=0.0, stage_started=time.time(),
                     meta=json.dumps(m))

    def segments(self, jid):
        return [(r["dur"], r["uri"], r["map"]) for r in self.q("SELECT * FROM segments WHERE job=? ORDER BY seq", jid)]

    def chunk_segments(self, jid, chunk):
        return [(r["dur"], r["uri"], r["map"]) for r in
                self.q("SELECT * FROM segments WHERE job=? AND chunk=? ORDER BY seq", jid, chunk)]

    def replace_chunk_segments(self, jid, chunk, entries):
        """New (duration, uri, map) for a chunk's segments, same count and order."""
        with self.tx():
            seqs = [r["seq"] for r in self.q("SELECT seq FROM segments WHERE job=? AND chunk=? ORDER BY seq", jid, chunk)]
            if len(seqs) != len(entries):
                raise ValueError(f"job {jid} chunk {chunk}: {len(seqs)} segments, {len(entries)} given")
            for seq, (d, uri, mp) in zip(seqs, entries):
                self.q("UPDATE segments SET dur=?, uri=?, map=? WHERE job=? AND seq=?", d, uri, mp, jid, seq)


    # -- markers
    def add_marker(self, jid, t, typ, comment):
        with self.tx():
            if self.one("SELECT COUNT(*) AS n FROM markers WHERE job=?", jid)["n"] >= MAX_MARKERS:
                raise ValueError(f"at most {MAX_MARKERS} markers per job")
            self.q("INSERT INTO markers (job, t, type, comment, created) VALUES (?,?,?,?,?)", jid, t, typ, comment, time.time())
            return self.one("SELECT * FROM markers WHERE id=last_insert_rowid()")

    def markers(self, jid):
        return self.q("SELECT * FROM markers WHERE job=? ORDER BY t, id", jid)

    def delete_marker(self, jid, mid):
        with self.tx():
            n = self.one("SELECT COUNT(*) AS n FROM markers WHERE id=? AND job=?", mid, jid)["n"]
            self.q("DELETE FROM markers WHERE id=? AND job=?", mid, jid)
            return n > 0


class _Tx:
    def __init__(self, db):
        self.db = db

    def __enter__(self):
        self.db.lock.acquire()
        self.db.c.execute("BEGIN IMMEDIATE")

    def __exit__(self, et, ev, tb):
        try:
            self.db.c.execute("ROLLBACK" if et else "COMMIT")
        finally:
            self.db.lock.release()
