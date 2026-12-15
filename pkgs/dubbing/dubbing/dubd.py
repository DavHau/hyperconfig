"""dubd: the dubbing orchestrator on som.

Two listeners (systemd sockets, LISTEN_FDNAMES `ui` and `worker`):
  ui      unix socket, only nginx may connect: the dashboard, its JSON API,
          the HLS of every job and the Stremio add-on. nginx puts the UI
          behind pocket-id and leaves only /dub/addon/<token>/ ungated
          (the add-on token is checked here).
  worker  TCP on som's mesh address, only vit's address passes the
          firewall; every request carries the shared worker token.
A scheduler thread walks each job through store.STAGES; CPU stages
(fetch, ffmpeg prepare, chunk mixing and HLS append) run here, GPU stages
are tasks the worker leases (docs/ai-dubbing.md, "Stage API").
"""
import hmac
import json
import logging
import os
import re
import shutil
import socket
import socketserver
import sys
import threading
import time
import traceback
import urllib.parse
import urllib.request
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler

from . import media, resolve, store, ui

log = logging.getLogger("dubd")

HEX40 = re.compile(r"^[0-9a-f]{40}$")
CONTENT = re.compile(r"^[0-9a-zA-Z_-]{1,64}$")
LANGS = {"th": "Thai", "de": "German", "en": "English", "zh": "Chinese", "ja": "Japanese", "es": "Spanish", "fr": "French"}
FILE_RE = re.compile(r"^[A-Za-z0-9_][A-Za-z0-9_.-]{0,80}$")
VIDEO_ID = resolve.VIDEO_ID
TASK_INPUTS = {
    "separate": ["audio.flac"],
    "transcribe": ["vocals.flac"],
    "translate": ["script.json"],
    "voice": ["vocals.flac", "lines.json"],
}
TASK_OUTPUTS = {
    "separate": ["vocals.flac", "background.flac"],
    "transcribe": ["script.json"],
    "translate": ["translation.json"],
    "voice": ["voice.flac"],
}
MAX_UPLOAD = 4 << 30
MAX_CLIP = 3 * 3600.0   # a clip job's section: at most this long
# a reference track's language (ISO 639-1, like `lang`) -> the tags a
# release's audio stream may carry for it
LANG_TAGS = {"th": ["tha", "th"], "de": ["ger", "deu", "de"], "en": ["eng", "en"], "zh": ["chi", "zho", "zh"],
             "ja": ["jpn", "ja"], "es": ["spa", "es"], "fr": ["fre", "fra", "fr"]}
REF_NAME = re.compile(r"^[A-Za-z0-9][A-Za-z0-9 ()._-]{0,39}$")
MAX_JSON = 64 << 20


def env(name, default=None):
    v = os.environ.get(name, default)
    if v is None:
        sys.exit(f"dubd: {name} is not set")
    return v


def read_secret(path):
    with open(path) as f:
        return f.read().strip()


def parse_size(s):
    """'20G', '512M', '0' -> bytes (IEC)."""
    s = s.strip().upper().rstrip("B").rstrip("I")
    mult = {"K": 1 << 10, "M": 1 << 20, "G": 1 << 30, "T": 1 << 40}
    return int(float(s[:-1]) * mult[s[-1]]) if s and s[-1] in mult else int(s)


def film_file_matches(movie_path, file_name):
    """Webtor's film id is for the file it matched the film to (its
    movie_path); another file of the torrent (a sample, a second cut) is
    not that film. No path: Webtor did not say, the resolver's own
    checks decide."""
    mpath = str(movie_path or "").rstrip("/")
    return not mpath or mpath.rsplit("/", 1)[-1] == str(file_name or "")


def finite(x, lo=0.0, hi=1e6):
    return isinstance(x, (int, float)) and not isinstance(x, bool) and lo <= x < hi


def parse_clip(c):
    """A job's optional section {start, end} (film seconds) -> (start, end)
    rounded to ms, or None. The rest of the film is never processed."""
    if c in (None, "", {}):
        return None
    if not isinstance(c, dict) or not finite(c.get("start")) or not finite(c.get("end")):
        raise ValueError("clip: {start, end} in seconds")
    st, en = round(float(c["start"]), 3), round(float(c["end"]), 3)
    if not 1.0 <= en - st <= MAX_CLIP:
        raise ValueError(f"clip: end - start between 1 s and {MAX_CLIP:.0f} s")
    return st, en


def parse_reference(r):
    """A job's optional reference audio {lang, name}: one more audio stream of
    the job's OWN source file (its language tag = lang), e.g. a release's
    official dub, offered as an extra track on the dashboard's player. Only
    a language and a label come from the request, never a path or URL."""
    if r in (None, "", {}):
        return None
    if not isinstance(r, dict) or r.get("lang") not in LANG_TAGS:
        raise ValueError("reference: {lang (" + ",".join(LANG_TAGS) + "), name}")
    name = str(r.get("name") or f"{LANGS[r['lang']]} (official)")
    if not REF_NAME.fullmatch(name):
        raise ValueError("reference: name of letters, digits, spaces, ()._- (max 40)")
    return {"lang": r["lang"], "name": name}


def validate_script(d):
    """A worker's script/translation: {"segments": [{start, end, ...}]}
    with finite, ordered times and short strings (dubd plans chunks and
    writes lines.json from it)."""
    segs = d.get("segments") if isinstance(d, dict) else None
    if not isinstance(segs, list) or len(segs) > 200_000:
        raise ValueError("segments: a list of at most 200000")
    for s in segs:
        if not isinstance(s, dict):
            raise ValueError("segment: an object")
        st, en = s.get("start"), s.get("end")
        if not all(isinstance(x, (int, float)) and not isinstance(x, bool) and 0 <= x < 1e6 for x in (st, en)) or en < st:
            raise ValueError("segment: start <= end, seconds")
        for k, v in s.items():
            if isinstance(v, str) and len(v) > 10_000:
                raise ValueError(f"segment: {k} too long")


class Dubd:
    def __init__(self):
        self.state = env("DUB_STATE_DIR")
        self.db = store.DB(os.path.join(self.state, "dubd.sqlite"))
        cred = os.environ.get("CREDENTIALS_DIRECTORY", "")
        self.worker_token = read_secret(os.path.join(cred, "worker-token"))
        self.addon_token = read_secret(os.path.join(cred, "addon-token"))
        self.webtor_key = read_secret(os.path.join(cred, "webtor-key"))
        self.webtor_url = env("DUB_WEBTOR_URL").rstrip("/")
        self.public_url = env("DUB_PUBLIC_URL").rstrip("/")   # https://webtor.davhau.com/dub
        self.lease_s = float(os.environ.get("DUB_LEASE_SECONDS", "120"))
        self.min_free = parse_size(os.environ.get("DUB_MIN_FREE", "20G"))
        self.chunk_target = float(os.environ.get("DUB_CHUNK_SECONDS", "180"))
        self.first_chunk = float(os.environ.get("DUB_FIRST_CHUNK_SECONDS", "60"))
        # where a job's Stremio video id comes from (./resolve.py); empty: skipped
        self.bitmagnet_url = os.environ.get("DUB_BITMAGNET_URL", "")
        self.cinemeta_url = os.environ.get("DUB_CINEMETA_URL", "").rstrip("/")
        self.link_queue, self.link_queue_lock = set(), threading.Lock()
        self.link_slots = threading.Semaphore(2)   # lookups at once (the start-up backfill)
        self.worker_seen = 0.0
        self.worker_state = {}
        self.wake = threading.Event()
        self.fetch_slot = threading.Semaphore(1)
        # held by every scheduler step and by deletes: a delete never races
        # a mix that would recreate the job's files
        self.step_lock = threading.Lock()
        self.logs = {}   # job -> [lines]

    # -- paths
    def jdir(self, jid, *p):
        return os.path.join(self.state, "jobs", str(int(jid)), *p)

    def jlog(self, jid, msg):
        line = time.strftime("%H:%M:%S ") + msg
        log.info("job %s: %s", jid, msg)
        self.logs.setdefault(jid, []).append(line)
        del self.logs[jid][:-200]

    # -- scheduler ----------------------------------------------------------
    def scheduler(self):
        while True:
            self.wake.wait(5)
            self.wake.clear()
            try:
                self.db.expire_leases()
                for j in self.db.jobs():
                    if j["state"] != "active":
                        continue
                    try:
                        with self.step_lock:
                            if self.db.job(j["id"]) is None:
                                continue
                            self.step(j)
                    except Exception as e:
                        self.jlog(j["id"], "failed: " + str(e)[:500])
                        log.error("job %s: %s", j["id"], traceback.format_exc())
                        self.db.set(j["id"], state="failed", error=str(e)[:2000])
            except Exception:
                log.error("scheduler: %s", traceback.format_exc())

    def step(self, j):
        jid, stage = j["id"], j["stage"]
        if stage == "queued":
            # one download/prepare at a time: the swarm's bandwidth and the
            # free-space check are per job
            if not self.fetch_slot.acquire(blocking=False):
                return
            self.db.advance(jid, "fetch")

            def run():
                try:
                    self.guard(jid, self.fetch)
                finally:
                    self.fetch_slot.release()
            threading.Thread(target=run, daemon=True).start()
        elif stage in store.GPU_WHOLE_FILM:
            t = self.db.task_of(jid, stage)
            if t is None:
                self.db.add_task(jid, stage)
                self.jlog(jid, f"{stage}: queued for the GPU worker")
            elif t["state"] == "done":
                nxt = store.STAGES[store.STAGES.index(stage) + 1]
                self.db.advance(jid, nxt)
                if nxt == "plan":
                    self.plan(jid)
            elif t["state"] == "failed":
                raise RuntimeError(f"{stage} failed: {t['error']}")
            else:
                self.db.set(jid, stage_progress=t["progress"])
        elif stage == "plan":   # after a restart or a retry
            self.plan(jid)
        elif stage == "voice":
            self.voice_step(j)

    def guard(self, jid, fn):
        try:
            fn(jid)
            if self.db.job(jid) is None:   # deleted while it ran
                shutil.rmtree(self.jdir(jid), ignore_errors=True)
        except Exception as e:
            if self.db.job(jid) is None:   # deleted meanwhile
                shutil.rmtree(self.jdir(jid), ignore_errors=True)
                return
            self.jlog(jid, "failed: " + str(e)[:500])
            log.error("job %s: %s", jid, traceback.format_exc())
            self.db.set(jid, state="failed", error=str(e)[:2000])
        self.wake.set()

    # fetch: the file through Webtor (its API's export link, on the local front)
    def export_url(self, j):
        u = (f"{self.webtor_url}/api/v1/resource/{j['infohash']}/export/"
             f"{urllib.parse.quote(j['content'], safe='')}?output=download")
        req = urllib.request.Request(u, headers={"Authorization": "Bearer " + self.webtor_key})
        with urllib.request.urlopen(req, timeout=120) as r:
            d = json.load(r)
        url = d["exports"]["download"]["url"]
        p = urllib.parse.urlsplit(url)
        if not p.path.startswith("/torrent-http-proxy/") or ".." in p.path:
            raise RuntimeError("unexpected download link from Webtor")
        # the link names the public host; fetch it on Webtor's local front
        local = self.webtor_url + p.path + ("?" + p.query if p.query else "")
        name = (d.get("source") or {}).get("name") or ""
        size = (d.get("source") or {}).get("size")
        return local, name, size

    def fetch(self, jid):
        j = self.db.job(jid)
        os.makedirs(self.jdir(jid), exist_ok=True)
        url, name, size = self.export_url(j)
        if name and not j["title"]:
            self.db.set(jid, title=name[:200])
            self.link_later(jid)   # a job from the API without a name
        clip = json.loads(j["meta"]).get("clip")
        if clip:
            return self.fetch_clip(jid, clip)
        self.db.set(jid, fetch_total=size)
        while shutil.disk_usage(self.state).free < (size or 0) * 1.5 + self.min_free:
            self.db.set(jid, error="waiting for disk space")
            time.sleep(30)
            if self.db.job(jid)["state"] != "active":
                return
        self.db.set(jid, error=None)
        dst = self.jdir(jid, "source")
        for attempt in range(1, 31):
            have = os.path.getsize(dst) if os.path.exists(dst) else 0
            if size and have >= size:
                break
            if attempt > 1:
                url, _, _ = self.export_url(j)   # links are short-lived
            req = urllib.request.Request(url, headers={"Range": f"bytes={have}-"} if have else {})
            try:
                with urllib.request.urlopen(req, timeout=300) as r, open(dst, "ab" if r.status == 206 else "wb") as f:
                    got = have if r.status == 206 else 0
                    last = 0.0
                    while True:
                        b = r.read(1 << 20)
                        if not b:
                            break
                        f.write(b)
                        got += len(b)
                        if time.time() - last > 2:
                            last = time.time()
                            self.db.set(jid, fetch_bytes=got, stage_progress=(got / size) if size else 0)
                            cur = self.db.job(jid)
                            if cur is None or cur["state"] != "active":
                                return
                if not size:
                    break
            except Exception as e:
                self.jlog(jid, f"fetch attempt {attempt}: {e}")
                time.sleep(min(60, 5 * attempt))
        have = os.path.getsize(dst)
        if size and have < size:
            raise RuntimeError("download incomplete")
        self.db.set(jid, fetch_bytes=have, stage_progress=1.0)
        self.jlog(jid, f"fetched {have >> 20} MiB")
        self.db.advance(jid, "prepare")
        self.prepare(jid)

    def fetch_clip(self, jid, clip):
        """A clip job: only its section (plus a margin) is read from Webtor's
        link, stream copy with the film's timestamps kept (-copyts); prepare
        cuts it frame-exact. Webtor fetches just the pieces those byte ranges
        need, so a few minutes of a 60 GB remux cost a few hundred MB."""
        url, _, _ = self.export_url(self.db.job(jid))
        while shutil.disk_usage(self.state).free < self.min_free:
            self.db.set(jid, error="waiting for disk space")
            time.sleep(30)
            if self.db.job(jid)["state"] != "active":
                return
        self.db.set(jid, error=None)
        st, en = clip["start"], clip["end"]
        pre = min(st, media.CLIP_MARGIN)
        dst = self.jdir(jid, "source")

        def progress(f):
            """Shows the progress; False (stop ffmpeg) once the job was
            paused or deleted."""
            cur = self.db.job(jid)
            if cur is None or cur["state"] != "active":
                return False
            self.db.set(jid, stage_progress=round(f, 3))
            return True
        for attempt in range(1, 11):
            if attempt > 1:
                url, _, _ = self.export_url(self.db.job(jid))   # links are short-lived
            try:
                if not media.cut_remote(url, st - pre, en - st + pre + media.CLIP_MARGIN, dst, progress=progress,
                                        errlog=self.jdir(jid, "fetch.err")):
                    return   # paused or deleted meanwhile (resume queues it again)
                break
            except Exception as e:
                self.jlog(jid, f"fetch attempt {attempt}: {str(e)[:300]}")
                if self.db.job(jid) is None or self.db.job(jid)["state"] != "active":
                    return
                time.sleep(min(60, 5 * attempt))
        else:
            raise RuntimeError("could not read the section from Webtor")
        have = os.path.getsize(dst)
        self.db.set(jid, fetch_bytes=have, fetch_total=have, stage_progress=1.0)
        self.jlog(jid, f"fetched the section {st:.1f}-{en:.1f}s ({have >> 20} MiB)")
        cur = self.db.job(jid)
        if cur is None or cur["state"] != "active":
            return
        self.db.advance(jid, "prepare")
        self.prepare(jid)

    # prepare: video copied into HLS once (a clip: cut and re-encoded);
    # original audio to AAC HLS and FLAC for the GPU; a reference track to AAC HLS
    def prepare(self, jid):
        src = self.jdir(jid, "source")
        info = media.probe(src)
        if not info["video"]:
            raise RuntimeError("no video stream")
        aud = media.pick_audio(info["audio"])
        if aud is None:
            raise RuntimeError("no audio stream")
        meta = self.db.meta(jid)
        clip, ref = meta.get("clip"), meta.get("reference")
        refaud = None
        if ref:
            refaud = media.pick_audio(info["audio"], prefer=tuple(LANG_TAGS[ref["lang"]]), strict=True)
            if refaud is None or refaud["index"] == aud["index"]:
                self.jlog(jid, f"reference: no {ref['lang']} audio stream in the file; none offered")
                refaud = None
        if clip:
            # the source holds the section with the film's timestamps
            dur = round(min(clip["end"], info["start"] + info["duration"]) - clip["start"], 3)
            if dur < 1:
                raise RuntimeError("the section is not in the file")
            cut = ["-seek_timestamp", "1", "-ss", f"{clip['start']:.3f}"]
            tlen = ["-t", f"{dur:.3f}"]
        else:
            dur, cut, tlen = info["duration"], [], []
        self.db.set(jid, duration=dur)
        hls = self.jdir(jid, "hls")
        for d in ("video", "orig", "dub") + (("ref",) if refaud else ()):
            os.makedirs(os.path.join(hls, d), exist_ok=True)
        # input options (before -i): they bound every output of the call
        inp = cut + tlen + media.untrusted_input(src)
        vcodec = info["video"].get("codec_name")
        self.jlog(jid, f"prepare: {dur:.0f}s, video {vcodec}, audio #{aud['index']} {aud.get('codec_name')}"
                  + (f", reference #{refaud['index']}" if refaud else "")
                  + (f", section {clip['start']:.1f}-{clip['end']:.1f}s of the film" if clip else ""))
        if clip:   # a frame-exact cut needs an encode; H.264 SDR <= 1080p plays everywhere
            venc = media.video_encode_args(info["video"])
            vcodecs = media.CLIP_CODECS
        else:
            venc = ["-c:v", "copy"] + (["-tag:v", "hvc1"] if vcodec == "hevc" else [])
            vcodecs = media.codec_string(info["video"])
        media.run([media.FFMPEG, "-nostdin", "-hide_banner", "-loglevel", "error", "-y"] + inp +
                  ["-map", "0:v:0", *venc, "-an", "-sn", "-dn", "-map_metadata", "-1"]
                  + media.hls_args(os.path.join(hls, "video", "v-"), "v-init.mp4", os.path.join(hls, "video", "index.m3u8")),
                  timeout=6 * 3600)
        self.db.set(jid, stage_progress=0.5)
        a = f"0:{aud['index']}"
        aac = ["-vn", "-sn", "-dn", "-c:a", "aac", "-b:a", "160k", "-ac", "2", "-ar", "48000", "-map_metadata", "-1"]
        refout = (["-map", f"0:{refaud['index']}", *aac]
                  + media.hls_args(os.path.join(hls, "ref", "r-"), "r-init.mp4", os.path.join(hls, "ref", "index.m3u8"))
                  if refaud else [])
        media.run([media.FFMPEG, "-nostdin", "-hide_banner", "-loglevel", "error", "-y"] + inp +
                  ["-map", a, *aac]
                  + media.hls_args(os.path.join(hls, "orig", "o-"), "o-init.mp4", os.path.join(hls, "orig", "index.m3u8"))
                  + ["-map", a, "-vn", "-sn", "-dn", "-ac", "2", "-ar", "48000", "-c:a", "flac", "-map_metadata", "-1",
                     self.jdir(jid, "audio.flac")] + refout,
                  timeout=6 * 3600)
        if clip:   # encoded: the bit rate is what was written
            vbytes = sum(os.path.getsize(os.path.join(hls, "video", f)) for f in os.listdir(os.path.join(hls, "video")))
            br = int(vbytes * 8 / dur)
            av = 0.0   # every stream of the cut starts at 0
        else:
            br = int(os.path.getsize(src) * 8 / dur) if dur else 5_000_000
            # audio.flac starts at 0; in the HLS the audio sits where the source put
            # it relative to the video, so the dub is shifted by the same offset
            av = float(aud.get("start_time") or 0) - info["start"]
        self.db.set_meta(jid, codecs=vcodecs, bandwidth=br + 200_000, av_offset=round(av, 3),
                         reference_track=bool(refaud))
        os.unlink(src)   # the HLS copy and audio.flac hold all we need
        self.jlog(jid, "prepared: video HLS, original audio, audio.flac" + (", reference audio" if refaud else ""))
        self.db.advance(jid, "separate")

    # plan: chunks for the voice stage, cut at pauses of the script
    def plan(self, jid):
        j = self.db.job(jid)
        with open(self.jdir(jid, "translation.json")) as f:
            segs = json.load(f)["segments"]
        bounds = media.plan_chunks(j["duration"], segs, target=self.chunk_target, first_target=self.first_chunk,
                                   lo=self.chunk_target * 2 / 3, hi=self.chunk_target * 2, first_lo=self.first_chunk / 2)
        self.db.set_chunks(jid, bounds)
        self.jlog(jid, f"plan: {len(bounds)} chunks")
        self.db.advance(jid, "voice")

    def chunk_inputs(self, jid, idx):
        """vocals and lines of one chunk, times relative to its start."""
        c = self.db.one("SELECT * FROM chunks WHERE job=? AND idx=?", jid, idx)
        d = self.jdir(jid, "chunks", f"{idx:04d}")
        os.makedirs(d, exist_ok=True)
        with open(self.jdir(jid, "translation.json")) as f:
            segs = json.load(f)["segments"]
        lines = [dict(s, start=round(float(s["start"]) - c["start"], 3), end=round(float(s["end"]) - c["start"], 3))
                 for s in media.segments_in(segs, c["start"], c["end"])]
        with open(os.path.join(d, "lines.json"), "w") as f:
            json.dump({"chunk": idx, "start": c["start"], "end": c["end"], "duration": round(c["end"] - c["start"], 3),
                       "lang": self.db.job(jid)["lang"], "lines": lines}, f)
        self.slice(self.jdir(jid, "vocals.flac"), c["start"], c["end"], os.path.join(d, "vocals.flac"))

    def slice(self, src, start, end, dst):
        media.run([media.FFMPEG, "-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-ss", f"{start:.3f}", "-t",
                   f"{end - start:.3f}"] + media.worker_audio(src) + ["-ac", "2", "-ar", "48000", "-c:a", "flac", dst], timeout=900)

    def voice_step(self, j):
        jid = j["id"]
        chunks = self.db.chunks(jid)
        # keep the worker two chunks ahead; mix in order
        queued = 0
        for c in chunks:
            t = self.db.task_of(jid, "voice", c["idx"])
            if c["state"] == "mixed":
                continue
            if t is None and queued < 2:
                self.chunk_inputs(jid, c["idx"])
                self.db.add_task(jid, "voice", c["idx"])
                t = self.db.task_of(jid, "voice", c["idx"])
            if t is None:
                break
            queued += 1
            if t["state"] == "failed":
                raise RuntimeError(f"voice chunk {c['idx']} failed: {t['error']}")
        nxt = next((c for c in chunks if c["state"] != "mixed"), None)
        if nxt is None:
            return self.finish(jid)
        t = self.db.task_of(jid, "voice", nxt["idx"])
        if t is not None and t["state"] == "done":
            self.mix(jid, nxt)
            self.wake.set()
        done = sum(1 for c in chunks if c["state"] == "mixed")
        self.db.set(jid, stage_progress=done / len(chunks))

    def mix(self, jid, c):
        d = self.jdir(jid, "chunks", f"{c['idx']:04d}")
        bg = os.path.join(d, "background.flac")
        self.slice(self.jdir(jid, "background.flac"), c["start"], c["end"], bg)
        wav = os.path.join(d, "mix.wav")
        dur = c["end"] - c["start"]
        media.run([media.FFMPEG, "-nostdin", "-hide_banner", "-loglevel", "error", "-y"] + media.worker_audio(bg)
                  + media.worker_audio(os.path.join(d, "voice.flac")) + ["-filter_complex",
                   f"[1:a]aresample=48000,apad[v];[0:a][v]amix=inputs=2:duration=first:normalize=0,atrim=0:{dur:.3f}[m]",
                   "-map", "[m]", "-ac", "2", "-ar", "48000", wav], timeout=900)
        off = self.db.meta(jid).get("av_offset", 0.0)
        entries = media.encode_chunk_audio(wav, self.jdir(jid, "hls", "dub"), c["idx"], c["start"] + off, c["end"] - c["start"])
        self.db.append_segments(jid, c["idx"], entries, c["end"])
        shutil.rmtree(d, ignore_errors=True)
        self.jlog(jid, f"chunk {c['idx']} mixed: dubbed up to {c['end']:.0f}s")

    def finish(self, jid):
        for f in ("audio.flac", "vocals.flac", "background.flac"):
            try:
                os.unlink(self.jdir(jid, f))
            except FileNotFoundError:
                pass
        shutil.rmtree(self.jdir(jid, "chunks"), ignore_errors=True)
        j = self.db.job(jid)
        self.db.set(jid, stage="done", state="done", stage_progress=1.0, dubbed_until=j["duration"])
        self.jlog(jid, "done; intermediates deleted")

    # -- the Stremio video id (./resolve.py) ---------------------------------
    def bitmagnet(self, infohash):
        """bitmagnet's classification of a torrent (GraphQL, its LAN front)."""
        q = ("query($h:[Hash20!]){ torrentContent { search(input:{infoHashes:$h, limit:1}) { items { "
             "contentType episodes { seasons { season episodes } } content { title releaseYear "
             "attributes { source key value } } torrent { name } } } } }")
        body = json.dumps({"query": q, "variables": {"h": [infohash]}}).encode()
        req = urllib.request.Request(self.bitmagnet_url, data=body, headers={"Content-Type": "application/json"})
        with urllib.request.urlopen(req, timeout=20) as r:
            d = json.loads(r.read(2_000_000))
        items = (((d.get("data") or {}).get("torrentContent") or {}).get("search") or {}).get("items") or []
        if not items:
            return None
        it = items[0]
        c = it.get("content") or {}
        imdb = next((a.get("value") for a in c.get("attributes") or []
                     if a.get("source") == "imdb" and a.get("key") == "id"), None)
        eps = [(s["season"], e) for s in ((it.get("episodes") or {}).get("seasons") or [])
               for e in (s.get("episodes") or [])]
        kind = {"movie": "movie", "tv_show": "series"}.get(it.get("contentType"))
        return {"kind": kind, "imdb": imdb, "title": c.get("title"), "year": c.get("releaseYear"),
                "episodes": eps, "torrent_name": (it.get("torrent") or {}).get("name")}

    def cinemeta(self, kind, query):
        """Stremio's own catalogue search (IMDb ids)."""
        u = f"{self.cinemeta_url}/catalog/{kind}/top/search={urllib.parse.quote(query, safe='')}.json"
        req = urllib.request.Request(u, headers={"User-Agent": "dubd"})
        with urllib.request.urlopen(req, timeout=20) as r:
            return json.loads(r.read(2_000_000)).get("metas") or []

    def link(self, jid):
        """Find the job's Stremio video id and display title; stores them in
        the job's meta (link: linked/unlinked + source or reason)."""
        # one lookup per job at a time: link_later's queue
        j = self.db.job(jid)
        if j is None:
            return
        m = json.loads(j["meta"])
        if m.get("video_id"):
            return
        r = resolve.resolve(
            file_name=j["title"], torrent_name=m.get("torrent", ""), infohash=j["infohash"],
            hint_video=m.get("hint_video"), hint_series=m.get("hint_series"),
            bitmagnet=self.bitmagnet if self.bitmagnet_url else None,
            cinemeta=self.cinemeta if self.cinemeta_url else None,
            log=lambda msg: self.jlog(jid, msg))
        # the store's lock (every write takes it): a manual id set
        # meanwhile wins
        with self.db.lock:
            cur = self.db.job(jid)
            if cur is None or json.loads(cur["meta"]).get("video_id"):
                return
            if r["video_id"]:
                self.db.set_meta(jid, video_id=r["video_id"], display_title=r["display_title"],
                                 link={"state": "linked", "source": r["source"]})
            else:
                self.db.set_meta(jid, display_title=r["display_title"] or m.get("display_title"),
                                 link={"state": "unlinked", "note": r["note"]})
        if r["video_id"]:
            self.jlog(jid, f"linked to Nuvio as {r['video_id']} ({r['display_title']}, from {r['source']})")
        else:
            self.jlog(jid, f"not linked to Nuvio: {r['note']}")
            log.warning("job %s: no Stremio video id: %s", jid, r["note"])

    def link_later(self, jid):
        with self.link_queue_lock:
            if jid in self.link_queue:   # already queued: one lookup per job at a time
                return
            self.link_queue.add(jid)

        def run():
            try:
                with self.link_slots:
                    self.link(jid)
            except Exception as e:
                log.error("job %s: link: %s", jid, traceback.format_exc())
                if self.db.job(jid) is not None:
                    self.db.set_meta(jid, link={"state": "unlinked", "note": f"resolver error: {str(e)[:200]}"})
            finally:
                with self.link_queue_lock:
                    self.link_queue.discard(jid)
        threading.Thread(target=run, daemon=True).start()

    # -- views -----------------------------------------------------------------
    def job_view(self, j):
        jid = j["id"]
        tasks = {f"{t['kind']}{'' if t['chunk'] is None else ':' + str(t['chunk'])}": dict(t)
                 for t in self.db.q("SELECT kind, chunk, state, progress, message, attempts FROM tasks WHERE job=?", jid)}
        chunks = self.db.chunks(jid)
        dur = j["duration"] or 0
        pct = (j["dubbed_until"] / dur * 100) if dur else 0
        eta = None
        if j["stage"] == "voice" and j["stage_started"] and j["dubbed_until"] > 0:
            mixed = [c for c in chunks if c["state"] == "mixed"]
            if mixed:
                done_s = sum(c["end"] - c["start"] for c in mixed)
                rate = done_s / max(1.0, time.time() - j["stage_started"])
                eta = (dur - j["dubbed_until"]) / rate if rate > 0 else None
        last = self.db.one("SELECT MAX(chunk) AS c FROM segments WHERE job=?", jid)["c"]
        meta = json.loads(j["meta"])
        return {
            "id": jid, "infohash": j["infohash"], "content": j["content"], "lang": j["lang"],
            "language": LANGS.get(j["lang"], j["lang"]), "title": j["title"], "stage": j["stage"],
            "stages": store.STAGES, "state": j["state"], "priority": j["priority"], "error": j["error"],
            "stage_progress": round(j["stage_progress"], 3), "duration": dur, "dubbed_until": j["dubbed_until"],
            "percent": round(pct, 1), "eta_seconds": round(eta) if eta else None,
            "fetch_bytes": j["fetch_bytes"], "fetch_total": j["fetch_total"],
            "chunks": [{"idx": c["idx"], "start": c["start"], "end": c["end"], "state": c["state"]} for c in chunks],
            "tasks": tasks, "sample_chunk": last, "video_id": meta.get("video_id"),
            "display_title": meta.get("display_title"), "link": meta.get("link") or {"state": "resolving"},
            "clip": meta.get("clip"), "reference": (meta.get("reference") or {}).get("name") if meta.get("reference_track") else None,
            "markers": self.db.one("SELECT COUNT(*) AS n FROM markers WHERE job=?", jid)["n"],
            "log": self.logs.get(jid, [])[-40:],
        }

    def gpu_view(self):
        age = time.time() - self.worker_seen if self.worker_seen else None
        return {"worker_seen_seconds_ago": round(age) if age is not None else None,
                "online": age is not None and age < 90, **self.worker_state}

    def playlist(self, jid, track, prefix):
        j = self.db.job(jid)
        if not j or j["stage"] not in ("voice", "done"):
            return None
        complete = j["state"] == "done"
        if track == "dub":
            return media.render_media_playlist(self.db.segments(jid), prefix, complete)
        with open(self.jdir(jid, "hls", track, "index.m3u8")) as f:
            entries = media.parse_media_playlist(f.read())
        return media.render_media_playlist(entries, prefix, complete, until=j["dubbed_until"], target=media.target_duration(entries))

    def master(self, jid, base, dub_only=False):
        j = self.db.job(jid)
        m = json.loads(j["meta"])
        name = f"{LANGS.get(j['lang'], j['lang'])} (AI dub)"
        tracks = [(name, j["lang"], f"{base}/dub.m3u8", True)]
        if not dub_only:
            tracks.append(("Original", "en", f"{base}/orig.m3u8", False))
            if m.get("reference_track"):
                ref = m.get("reference") or {}
                tracks.append((ref.get("name") or "Reference", ref.get("lang") or "und", f"{base}/ref.m3u8", False))
        return media.render_master(tracks, f"{base}/video.m3u8", m.get("bandwidth", 5_000_000), m.get("codecs"))

    def sample(self, jid, chunk, prefix):
        """The playlists of one finished chunk: the newest dubbed minutes."""
        segs = [(r["dur"], r["uri"], r["map"]) for r in
                self.db.q("SELECT * FROM segments WHERE job=? AND chunk=? ORDER BY seq", jid, chunk)]
        return media.render_media_playlist(segs, prefix, True) if segs else None

    def migrate_dub_timeline(self, jid):
        """Dub fragments mixed before the film-timeline fix (each chunk's
        tfdt from 0, its offset only in an edit list of its own init): put
        them on the film's timeline in place (./media.film_timeline), so
        finished jobs seek without a re-dub. Chunk by chunk: new files
        first, then the rows, then the old files; a crash in between
        re-runs the chunk from its old files. Returns the chunks moved."""
        d = self.jdir(jid, "hls", "dub")
        off = self.db.meta(jid).get("av_offset", 0.0)
        moved = 0
        for c in self.db.chunks(jid):
            segs = self.db.chunk_segments(jid, c["idx"])
            if not segs or all(mp == media.DUB_INIT or (mp or "").startswith("f") for _, _, mp in segs):
                continue
            old_init = segs[0][2]
            if old_init is None or any(mp != old_init for _, _, mp in segs):
                raise RuntimeError(f"chunk {c['idx']}: unexpected init segments")
            new = media.film_timeline(d, c["idx"], segs, c["start"] + off, os.path.join(d, old_init),
                                      duration=c["end"] - c["start"])
            self.db.replace_chunk_segments(jid, c["idx"], new)
            for _, uri, _ in segs:
                os.unlink(os.path.join(d, uri))
            os.unlink(os.path.join(d, old_init))
            try:   # the playlist ffmpeg left next to the old fragments (never served)
                os.unlink(os.path.join(d, f"c{c['idx']:04d}.m3u8"))
            except FileNotFoundError:
                pass
            moved += 1
        return moved

    def migrate(self):
        for j in self.db.jobs():
            if not os.path.isdir(self.jdir(j["id"], "hls", "dub")):
                continue
            try:
                n = self.migrate_dub_timeline(j["id"])
                if n:
                    self.jlog(j["id"], f"dub track moved onto the film's timeline ({n} chunks)")
            except Exception as e:   # the job stays as it was; it plays as before
                log.error("job %s: dub timeline migration failed: %s", j["id"], e)


def make_handler(app, kind):
    class H(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        server_version = "dubd"

        def log_message(self, fmt, *a):
            log.debug("%s %s", kind, fmt % a)

        def address_string(self):
            return kind

        def send(self, code, body=b"", ctype="text/plain; charset=utf-8", headers=None):
            if isinstance(body, str):
                body = body.encode()
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Content-Type-Options", "nosniff")
            for k, v in (headers or {}).items():
                self.send_header(k, v)
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(body)

        def json(self, obj, code=200):
            self.send(code, json.dumps(obj), "application/json")

        def body(self, limit=1 << 20):
            n = int(self.headers.get("Content-Length") or 0)
            if n < 0 or n > limit:
                raise ValueError("bad body length")
            return self.rfile.read(n) if n else b""

        def sendfile(self, path, ctype):
            try:
                st = os.stat(path)
            except FileNotFoundError:
                return self.send(404, "not found\n")
            self.send_response(200)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(st.st_size))
            self.send_header("Cache-Control", "max-age=86400")
            self.end_headers()
            if self.command == "HEAD":
                return
            with open(path, "rb") as f:
                shutil.copyfileobj(f, self.wfile, 1 << 20)

        def route(self):
            path = urllib.parse.urlsplit(self.path).path
            # Stremio sends series ids as tt..%3AS%3AE; nothing else may be encoded
            path = re.sub(r"%3[aA]", ":", path)
            if "%" in path or "/." in path or "//" in path:
                return self.send(400, "bad path\n")
            try:
                if kind == "worker":
                    return worker_route(app, self, path)
                return ui_route(app, self, path)
            except (ValueError, KeyError, json.JSONDecodeError) as e:
                return self.send(400, f"bad request: {e}\n")
            except BrokenPipeError:
                pass
            except Exception:
                log.error("%s %s: %s", kind, path, traceback.format_exc())
                return self.send(500, "internal error\n")

        do_GET = do_HEAD = do_POST = do_PUT = do_DELETE = route
    return H


def worker_route(app, h, path):
    tok = h.headers.get("Authorization", "")
    if not hmac.compare_digest(tok.encode(), ("Bearer " + app.worker_token).encode()):
        return h.send(401, "unauthorized\n")
    app.worker_seen = time.time()
    p = path.split("/")
    # /worker/v1/<verb>...
    if p[:3] != ["", "worker", "v1"]:
        return h.send(404, "not found\n")
    rest = p[3:]
    if rest == ["lease"] and h.command == "POST":
        req = json.loads(h.body() or b"{}")
        app.worker_state = {"gpu": req.get("gpu", {}), "worker": req.get("worker", {})}
        if req.get("gpu", {}).get("yielding"):
            return h.send(204)
        kinds = [k for k in req.get("kinds", list(TASK_INPUTS)) if k in TASK_INPUTS]
        t = app.db.lease(kinds, app.lease_s) if kinds else None
        if not t:
            return h.send(204)
        j = app.db.job(t["job"])
        if j is None:
            return h.send(204)
        if t["kind"] == "voice":
            os.path.exists(app.jdir(j["id"], "chunks", f"{t['chunk']:04d}", "lines.json")) or app.chunk_inputs(j["id"], t["chunk"])
        app.jlog(j["id"], f"{t['kind']}{'' if t['chunk'] is None else ' chunk ' + str(t['chunk'])}: leased by the worker (attempt {t['attempts']})")
        return h.json({"task": {"id": t["id"], "kind": t["kind"], "job": j["id"], "chunk": t["chunk"], "lang": j["lang"],
                                "title": j["title"], "duration": j["duration"], "inputs": TASK_INPUTS[t["kind"]],
                                "outputs": TASK_OUTPUTS[t["kind"]], "lease_seconds": app.lease_s}})
    if len(rest) >= 2 and rest[0] == "tasks" and rest[1].isdigit():
        t = app.db.task(int(rest[1]))
        if not t:
            return h.send(404, "no such task\n")
        if t["state"] != "leased" or app.db.job(t["job"])["state"] != "active":
            return h.send(410, "task no longer yours\n")   # cancelled, paused or re-leased
        jid = t["job"]
        cdir = app.jdir(jid, "chunks", f"{t['chunk']:04d}") if t["kind"] == "voice" else app.jdir(jid)
        if len(rest) == 4 and rest[2] == "input" and h.command in ("GET", "HEAD"):
            name = rest[3]
            if name not in TASK_INPUTS[t["kind"]]:
                return h.send(404, "no such input\n")
            return h.sendfile(os.path.join(cdir, name), "application/octet-stream")
        if len(rest) == 4 and rest[2] == "output" and h.command == "PUT":
            name = rest[3]
            if name not in TASK_OUTPUTS[t["kind"]]:
                return h.send(404, "no such output\n")
            try:
                n = int(h.headers.get("Content-Length") or -1)
            except ValueError:
                n = -1
            if n < 0 or n > (MAX_JSON if name.endswith(".json") else MAX_UPLOAD):
                return h.send(413, "missing length or too large\n")
            if shutil.disk_usage(app.state).free - n < app.min_free // 2:
                return h.send(507, "no space\n")
            tmp = os.path.join(cdir, "." + name + ".part")
            try:
                with open(tmp, "wb") as f:
                    left = n
                    while left:
                        b = h.rfile.read(min(left, 1 << 20))
                        if not b:
                            raise ValueError("short upload")
                        f.write(b)
                        left -= len(b)
            except Exception:
                try:
                    os.unlink(tmp)
                except FileNotFoundError:
                    pass
                raise
            if name.endswith(".json"):
                try:
                    with open(tmp) as f:
                        validate_script(json.load(f))
                except ValueError:   # JSONDecodeError included
                    os.unlink(tmp)
                    raise
            os.replace(tmp, os.path.join(cdir, name))
            return h.send(204)
        if len(rest) == 3 and rest[2] == "heartbeat" and h.command == "POST":
            req = json.loads(h.body() or b"{}")
            prog = req.get("progress")
            app.db.renew(t["id"], app.lease_s, float(prog) if prog is not None else None, str(req.get("message", ""))[:200] or None)
            if "gpu" in req:
                app.worker_state["gpu"] = req["gpu"]
            return h.json({"lease_seconds": app.lease_s})
        if len(rest) == 3 and rest[2] == "done" and h.command == "POST":
            missing = [o for o in TASK_OUTPUTS[t["kind"]] if not os.path.exists(os.path.join(cdir, o))]
            if missing:
                return h.send(409, f"missing outputs: {', '.join(missing)}\n")
            app.db.finish_task(t["id"])
            app.jlog(jid, f"{t['kind']}{'' if t['chunk'] is None else ' chunk ' + str(t['chunk'])}: done on the worker")
            app.wake.set()
            return h.send(204)
        if len(rest) == 3 and rest[2] in ("fail", "yield") and h.command == "POST":
            req = json.loads(h.body() or b"{}")
            if rest[2] == "yield":   # preempted for the GPU's owners: back to the queue, no attempt spent
                app.db.q("UPDATE tasks SET state='pending', lease_until=NULL, attempts=MAX(attempts-1,0), message='yielded the GPU' WHERE id=?", t["id"])
                app.jlog(jid, f"{t['kind']}: worker yielded the GPU")
            else:
                st = app.db.fail_task(t["id"], str(req.get("error", "unknown"))[:2000])
                app.jlog(jid, f"{t['kind']}: worker failed ({st}): {str(req.get('error'))[:300]}")
            app.wake.set()
            return h.send(204)
    return h.send(404, "not found\n")


def hls_file(app, h, jid, rest):
    """/<track>/<file> of a job's HLS."""
    if len(rest) != 2 or rest[0] not in ("video", "orig", "dub", "ref") or not FILE_RE.match(rest[1]):
        return h.send(404, "not found\n")
    name = rest[1]
    if not (name.endswith(".m4s") or name.endswith(".mp4")):
        return h.send(404, "not found\n")
    return h.sendfile(app.jdir(jid, "hls", rest[0], name), "video/mp4" if rest[0] == "video" else "audio/mp4")


def serve_hls(app, h, jid, rest, base, dub_only=False):
    j = app.db.job(jid)
    if not j:
        return h.send(404, "no such job\n")
    m3u8 = "application/vnd.apple.mpegurl"
    if rest == ["master.m3u8"]:
        if j["stage"] not in ("voice", "done"):
            return h.send(409, "not playable yet\n")
        return h.send(200, app.master(jid, base, dub_only), m3u8)
    if len(rest) == 1 and rest[0] in ("video.m3u8", "orig.m3u8", "dub.m3u8", "ref.m3u8"):
        tr = rest[0][:-5]
        if tr == "ref" and (dub_only or not json.loads(j["meta"]).get("reference_track")):
            return h.send(404, "no reference track\n")
        pl = app.playlist(jid, tr, f"{base}/{tr}")
        return h.send(200, pl, m3u8) if pl else h.send(409, "not playable yet\n")
    if len(rest) == 2 and rest[0] == "sample" and rest[1].endswith(".m3u8") and rest[1][:-5].isdigit():
        pl = app.sample(jid, int(rest[1][:-5]), f"{base}/dub")
        return h.send(200, pl, m3u8) if pl else h.send(404, "no such chunk\n")
    if dub_only and rest[:1] == ["ref"]:   # the add-on's master has no reference track
        return h.send(404, "not found\n")
    return hls_file(app, h, jid, rest)


def ui_route(app, h, path):
    p = path.split("/")[1:]
    if p[:1] != ["dub"]:
        return h.send(404, "not found\n")
    p = p[1:]
    # --- ungated (nginx): the Stremio add-on, token checked here
    if p[:1] == ["addon"]:
        if len(p) < 3 or not hmac.compare_digest(p[1].encode(), app.addon_token.encode()):
            return h.send(404, "not found\n")
        return addon_route(app, h, p[2:], f"{app.public_url}/addon/{p[1]}")
    # --- behind pocket-id from here (nginx); state changes need the header
    #     a cross-site form cannot send (and nginx's fetch-metadata gate)
    if h.command in ("POST", "PUT", "DELETE") and h.headers.get("X-Dub-Request") != "1":
        return h.send(403, "missing X-Dub-Request\n")
    if p in ([], [""]):
        return h.send(200, ui.DASHBOARD, "text/html; charset=utf-8", {"Content-Security-Policy": ui.CSP})
    if p == ["new"]:
        return h.send(200, ui.NEW, "text/html; charset=utf-8", {"Content-Security-Policy": ui.CSP})
    if p == ["static", "hls.js"]:
        return h.sendfile(os.environ["DUB_HLSJS"], "text/javascript")
    if p == ["static", "app.js"]:
        return h.send(200, ui.APP_JS, "text/javascript")
    if p == ["api", "jobs"] and h.command in ("GET", "HEAD"):
        return h.json({"jobs": [app.job_view(j) for j in app.db.jobs()], "gpu": app.gpu_view(),
                       "languages": LANGS, "addon": None})
    if p == ["api", "addon"] and h.command == "GET":
        return h.json({"manifest": f"{app.public_url}/addon/{app.addon_token}/manifest.json"})
    if p == ["api", "jobs"] and h.command == "POST":
        req = json.loads(h.body())
        ih = str(req.get("infohash", "")).lower()
        content, lang = str(req.get("content", "")), str(req.get("lang", ""))
        if not HEX40.match(ih) or not CONTENT.match(content) or lang not in LANGS:
            raise ValueError("infohash (40 hex), content (file id or index) and lang (" + ",".join(LANGS) + ") required")
        title = re.sub(r"[\x00-\x1f]", "", str(req.get("title", "")))[:200]
        # hints from Webtor's page (the button): its IMDb match and the
        # torrent's name; dubd works out the Stremio id from them (./resolve.py)
        hints = {"hint_video": str(req.get("video_id") or ""), "hint_series": str(req.get("series_id") or ""),
                 "torrent": re.sub(r"[\x00-\x1f]", "", str(req.get("torrent") or ""))[:300]}
        # Webtor's film id holds for the file it matched the film to only
        # (not a sample or featurette next to it)
        if not VIDEO_ID.match(hints["hint_video"]) or not film_file_matches(req.get("movie_path"), title):
            hints["hint_video"] = ""
        if not resolve.IMDB.match(hints["hint_series"]):
            hints["hint_series"] = ""
        # optional: a section of the film only, and a reference audio track
        # of the same file (docs/ai-dubbing.md, "Clip jobs")
        clip, ref = parse_clip(req.get("clip")), parse_reference(req.get("reference"))
        variant = f"clip:{clip[0]:.3f}-{clip[1]:.3f}" if clip else ""
        # clip and reference go in with the row (one transaction): the
        # scheduler never sees a clip job without its section
        jid, new = app.db.create_job(ih, content, lang, title, variant,
                                     meta={**({"clip": {"start": clip[0], "end": clip[1]}} if clip else {}),
                                           **({"reference": ref} if ref else {})})
        if new or not app.db.meta(jid).get("video_id"):
            app.db.set_meta(jid, **{k: v for k, v in hints.items() if v})
            app.link_later(jid)
        if new:
            app.jlog(jid, f"created: {title or ih} -> {lang}" + (f", section {clip[0]:.1f}-{clip[1]:.1f}s" if clip else "")
                     + (f", reference {ref['name']}" if ref else ""))
        elif ref and app.db.meta(jid).get("reference") != ref:
            app.jlog(jid, "a request with another reference track was ignored: the job exists (delete it to change)")
        app.wake.set()
        return h.json({"id": jid, "created": new, "dashboard": f"{app.public_url}/#job-{jid}"}, 201 if new else 200)
    if len(p) >= 3 and p[:2] == ["api", "jobs"] and p[2].isdigit():
        jid = int(p[2])
        j = app.db.job(jid)
        if not j:
            return h.send(404, "no such job\n")
        act = p[3:]
        if act == [] and h.command == "GET":
            return h.json(app.job_view(j))
        if act == [] and h.command == "DELETE":
            with app.step_lock:
                app.db.release_job_tasks(jid)
                app.db.q("DELETE FROM jobs WHERE id=?", jid)
                shutil.rmtree(app.jdir(jid), ignore_errors=True)
            app.logs.pop(jid, None)
            return h.send(204)
        if act == ["pause"] and h.command == "POST":
            if j["state"] == "active":
                app.db.set(jid, state="paused")
                app.db.release_job_tasks(jid)
            return h.send(204)
        if act == ["resume"] and h.command == "POST":
            if j["state"] in ("paused", "failed"):
                if j["state"] == "failed":
                    app.db.q("UPDATE tasks SET state='pending', attempts=0 WHERE job=? AND state='failed'", jid)
                    if j["stage"] in ("fetch", "prepare"):
                        app.db.set(jid, stage="queued")
                elif j["stage"] in ("fetch",):
                    app.db.set(jid, stage="queued")   # restart the download thread (it resumes)
                app.db.set(jid, state="active", error=None)
                app.wake.set()
            return h.send(204)
        if act == ["priority"] and h.command == "POST":
            req = json.loads(h.body())
            app.db.set(jid, priority=max(-10, min(10, int(req["priority"]))))
            return h.send(204)
        if act == ["markers"] and h.command in ("GET", "HEAD"):
            return h.json(markers_view(app, j))
        if act == ["markers"] and h.command == "POST":
            req = json.loads(h.body(16 << 10))
            if not isinstance(req, dict):
                raise ValueError("a JSON object")
            t, typ = req.get("t"), req.get("type")
            if not finite(t):
                raise ValueError("t: film seconds")
            if typ not in store.MARKER_TYPES:
                raise ValueError("type: one of " + ", ".join(store.MARKER_TYPES))
            comment = re.sub(r"[\x00-\x1f\x7f]", " ", str(req.get("comment") or ""))[:2000].strip()
            m = app.db.add_marker(jid, round(float(t), 3), typ, comment)
            return h.json(marker_view(j, m), 201)
        if len(act) == 2 and act[0] == "markers" and act[1].isdigit() and h.command == "DELETE":
            return h.send(204) if app.db.delete_marker(jid, int(act[1])) else h.send(404, "no such marker\n")
        if act == ["video-id"] and h.command == "POST":
            req = json.loads(h.body())
            vid = str(req.get("video_id") or "")
            if vid and not VIDEO_ID.match(vid):
                raise ValueError("video_id: an IMDb id")
            app.db.set_meta(jid, video_id=vid or None, link={"state": "linked", "source": "manual"} if vid else None)
            if not vid:
                app.link_later(jid)   # cleared: work it out again
            return h.send(204)
    if len(p) >= 3 and p[0] == "hls" and p[1].isdigit():
        return serve_hls(app, h, int(p[1]), p[2:], f"{app.public_url}/hls/{p[1]}")
    return h.send(404, "not found\n")


def marker_view(j, m):
    """A marker: `t` in film seconds; `player_t` where it sits on the job's
    own player (a clip job's player starts at the section's start)."""
    clip = json.loads(j["meta"]).get("clip")
    off = clip["start"] if clip else 0.0
    return {"id": m["id"], "t": m["t"], "player_t": round(m["t"] - off, 3), "type": m["type"],
            "comment": m["comment"], "created": m["created"]}


def markers_view(app, j):
    meta = json.loads(j["meta"])
    return {"job": j["id"], "title": meta.get("display_title") or j["title"], "lang": j["lang"],
            "clip": meta.get("clip"), "types": store.MARKER_TYPES,
            "markers": [marker_view(j, m) for m in app.db.markers(j["id"])]}


def addon_route(app, h, p, base):
    cors = {"Access-Control-Allow-Origin": "*"}
    if p == ["manifest.json"]:
        return h.send(200, json.dumps({
            "id": "com.davhau.dubd", "version": "0.1.0", "name": "AI dubs",
            "description": "AI-dubbed audio for films in Webtor, playable while dubbing",
            "resources": ["stream"], "types": ["movie", "series"], "idPrefixes": ["tt"], "catalogs": []}),
            "application/json", cors)
    if len(p) == 3 and p[0] == "stream" and p[1] in ("movie", "series") and p[2].endswith(".json"):
        vid = p[2][:-5]
        if not VIDEO_ID.match(vid):
            return h.send(200, json.dumps({"streams": []}), "application/json", cors)
        streams = []
        for j in app.db.jobs():
            jm = json.loads(j["meta"])
            # a clip job (a section, for listening tests) is no dub of the film
            if jm.get("video_id") != vid or jm.get("clip") or j["variant"] or j["stage"] not in ("voice", "done") or j["dubbed_until"] <= 0:
                continue
            v = app.job_view(j)
            lang = v["language"]
            status = "" if j["state"] == "done" else f" - {v['percent']:.0f}% done"
            streams.append({"name": f"{lang} dub (AI)", "title": f"{lang} dub (AI){status}\n{v['display_title'] or j['title']}",
                            "url": f"{base}/hls/{j['id']}/dub-only/master.m3u8",
                            "behaviorHints": {"notWebReady": False, "bingeGroup": f"dubd-{j['lang']}"}})
        return h.send(200, json.dumps({"streams": streams}), "application/json", cors)
    if len(p) >= 3 and p[0] == "hls" and p[1].isdigit():
        jid = int(p[1])
        if p[2] == "dub-only":
            return serve_hls(app, h, jid, p[3:], f"{base}/hls/{jid}/dub-only", dub_only=True)
    return h.send(404, "not found\n")


class Server(socketserver.ThreadingMixIn, socketserver.BaseServer):
    daemon_threads = True

    def __init__(self, sock, handler):
        socketserver.BaseServer.__init__(self, sock.getsockname(), handler)
        self.socket = sock

    def fileno(self):
        return self.socket.fileno()

    def handle_error(self, request, client_address):
        e = sys.exc_info()[1]
        if isinstance(e, (BrokenPipeError, ConnectionResetError)):
            return
        log.error("request: %s", traceback.format_exc())

    def get_request(self):
        c, a = self.socket.accept()
        return c, a or ("unix", 0)

    def shutdown_request(self, request):
        try:
            request.shutdown(socket.SHUT_WR)
        except OSError:
            pass
        request.close()


def listeners():
    """systemd socket activation: {name: socket}."""
    if os.environ.get("LISTEN_PID") != str(os.getpid()):
        sys.exit("dubd: no sockets passed (run through dubd.socket / dubd-worker.socket)")
    n = int(os.environ.get("LISTEN_FDS", "0"))
    names = os.environ.get("LISTEN_FDNAMES", "").split(":")
    if len(set(names)) != n:
        names = ["ui", "worker"][:n]   # unnamed: in the order ui, worker
    out = {}
    for i in range(n):
        s = socket.socket(fileno=3 + i)
        out[names[i] if i < len(names) else str(i)] = s
    return out


def main():
    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(name)s: %(message)s")
    app = Dubd()
    # leases survive a restart: the worker's heartbeats renew them, and
    # expire_leases() returns those nobody renews
    # job directories without a job (a delete raced an upload)
    jobs_dir = os.path.join(app.state, "jobs")
    if os.path.isdir(jobs_dir):
        known = {str(j["id"]) for j in app.db.jobs()}
        for n in os.listdir(jobs_dir):
            if n not in known:
                shutil.rmtree(os.path.join(jobs_dir, n), ignore_errors=True)
    # a download or prepare that was running restarts (the download resumes)
    app.db.q("UPDATE jobs SET stage='queued' WHERE state='active' AND stage IN ('fetch', 'prepare')")
    # dub tracks mixed before the film-timeline fix: fixed in place, once
    app.migrate()
    # jobs from before automatic linking, or whose lookup failed: try again
    for j in app.db.jobs():
        if not json.loads(j["meta"]).get("video_id"):
            app.link_later(j["id"])
    socks = listeners()
    threads = []
    for name, kind in (("ui", "ui"), ("worker", "worker")):
        if name in socks:
            srv = Server(socks[name], make_handler(app, kind))
            t = threading.Thread(target=srv.serve_forever, daemon=True)
            t.start()
            threads.append(t)
    log.info("dubd: serving %s", ", ".join(socks))
    app.scheduler()


if __name__ == "__main__":
    main()
