"""Browser check of the dub dashboard's player (headless Chromium over the
DevTools pipe, no listening port): opens the dashboard, plays a job on
the full player, seeks to several positions across the dubbed range
(chunk 3+ included) and asserts the player lands there with audio AND
video buffered and decoding at that position, that switching the audio
track (dub / Original) keeps the position, and that the sample button
plays picture plus dub from the newest chunk's start and stops at its end.
With --markers: the marker tool the way Dave uses it (key M pauses and
opens the form at the film time, type + comment, Enter saves and playback
resumes, Esc cancels), the marker survives a reload, is listed, a click
on its row seeks there, its delete button removes it (API checked too).

Requests the page makes can be mapped to another origin (--map
https://webtor.example=http://127.0.0.1:8443, with extra --header
lines): Chromium hands each one to this script (Fetch domain), which
fetches it from the mapped origin and fulfils it, invisible to the page.
That serves the absolute https URLs of the playlists from a plain-HTTP
test vhost, a local dubd, or an ssh tunnel to som's ui.sock.

Usage: browser_check.py --chromium BIN --url URL/dub/ --job ID
       [--map FROM=TO] [--header 'K: V'] [--positions 30,250,...]
       [--sample] [--markers] [--expect-fail]
Exit 0: every check passed (with --expect-fail: at least one failed).
"""
import argparse
import base64
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request


class CDP:
    def __init__(self, chromium, maps, headers, log):
        self.maps, self.headers, self.log = maps, headers, log
        self.dir = tempfile.mkdtemp(prefix="cr.", dir=os.environ.get("TMPDIR") or "/tmp")
        r_cmd, self.w_cmd = os.pipe()
        self.r_out, w_out = os.pipe()

        def fds():
            # via fresh copies: dup2 onto the same number would keep CLOEXEC
            a, b = os.dup(r_cmd), os.dup(w_out)
            os.dup2(a, 3)
            os.dup2(b, 4)
        env = {"HOME": self.dir, "XDG_CONFIG_HOME": self.dir, "XDG_CACHE_HOME": self.dir, "TMPDIR": self.dir,
               "PATH": "/run/current-system/sw/bin:/usr/bin:/bin"}
        self.proc = subprocess.Popen(
            [chromium, "--headless=new", "--no-sandbox", "--disable-gpu", "--remote-debugging-pipe",
             "--autoplay-policy=no-user-gesture-required", "--mute-audio", "--no-first-run",
             "--disable-background-networking", "--disable-component-update", "--disable-dev-shm-usage",
             f"--user-data-dir={self.dir}/profile", "about:blank"],
            preexec_fn=fds, close_fds=False, env=env, stdout=subprocess.DEVNULL, stderr=open(os.path.join(self.dir, "stderr"), "w"))
        os.close(r_cmd)
        os.close(w_out)
        self.buf, self.next_id, self.session, self.events = b"", 0, None, []
        self.fetched, self.replies = {}, {}

    def close(self):
        try:
            self.proc.kill()
            self.proc.wait(10)
        finally:
            shutil.rmtree(self.dir, ignore_errors=True)

    def _read(self, timeout):
        import select
        while b"\0" not in self.buf:
            r, _, _ = select.select([self.r_out], [], [], timeout)
            if not r:
                return None
            data = os.read(self.r_out, 1 << 20)
            if not data:
                raise RuntimeError("chromium closed the pipe (crashed?)")
            self.buf += data
        msg, self.buf = self.buf.split(b"\0", 1)
        return json.loads(msg)

    def send(self, method, params=None, session=True, timeout=60):
        self.next_id += 1
        i = self.next_id
        m = {"id": i, "method": method, "params": params or {}}
        if session and self.session:
            m["sessionId"] = self.session
        os.write(self.w_cmd, json.dumps(m).encode() + b"\0")
        deadline = time.time() + timeout
        while time.time() < deadline:
            if i in self.replies:
                msg = self.replies.pop(i)
                if "error" in msg:
                    raise RuntimeError(f"{method}: {msg['error']}")
                return msg.get("result", {})
            msg = self._read(1)
            if msg is None:
                continue
            if "id" in msg:   # ours, or an outer call's (requests are fulfilled re-entrantly)
                self.replies[msg["id"]] = msg
                continue
            self._event(msg)
        raise TimeoutError(method)

    def pump(self, seconds):
        """Handle events (fulfil requests) for `seconds`."""
        end = time.time() + seconds
        while time.time() < end:
            msg = self._read(max(0.01, end - time.time()))
            if msg and "id" in msg:
                self.replies[msg["id"]] = msg
            elif msg:
                self._event(msg)

    def _event(self, msg):
        if msg.get("method") == "Fetch.requestPaused":
            return self._fulfil(msg["params"])
        if msg.get("method") == "Runtime.exceptionThrown":
            self.events.append(("exception", msg["params"]["exceptionDetails"].get("text"),
                                json.dumps(msg["params"]["exceptionDetails"].get("exception", {}).get("description", ""))[:300]))
        if msg.get("method") == "Runtime.consoleAPICalled" and msg["params"]["type"] in ("error", "warning"):
            self.events.append(("console", " ".join(str(a.get("value", a.get("description", ""))) for a in msg["params"]["args"])[:300]))

    def _fulfil(self, p):
        rid, req = p["requestId"], p["request"]
        url = req["url"]
        for src, dst in self.maps:
            if url.startswith(src):
                url = dst + url[len(src):]
                break
        else:
            return self.send("Fetch.continueRequest", {"requestId": rid})
        hdrs = {k: v for k, v in req.get("headers", {}).items() if k.lower() in ("range", "content-type", "x-dub-request", "accept")}
        hdrs.update(self.headers)
        body = (req.get("postData") or "").encode() or None
        r = urllib.request.Request(url, data=body if req["method"] in ("POST", "PUT") else None, method=req["method"], headers=hdrs)
        try:
            with urllib.request.urlopen(r, timeout=60) as resp:
                code, rh, data = resp.status, resp.headers, resp.read()
        except urllib.error.HTTPError as e:
            code, rh, data = e.code, e.headers, e.read()
        except Exception as e:   # unreachable: the page sees a network error
            self.log(f"fetch {url}: {e}")
            return self.send("Fetch.failRequest", {"requestId": rid, "errorReason": "ConnectionFailed"})
        self.fetched[code] = self.fetched.get(code, 0) + 1
        out = [{"name": k, "value": v} for k, v in rh.items() if k.lower() not in ("transfer-encoding", "connection", "content-encoding")]
        self.send("Fetch.fulfillRequest", {"requestId": rid, "responseCode": code, "responseHeaders": out,
                                           "body": base64.b64encode(data).decode()})

    def js(self, expr, timeout=30):
        r = self.send("Runtime.evaluate", {"expression": expr, "returnByValue": True, "awaitPromise": True}, timeout=timeout)
        if "exceptionDetails" in r:
            raise RuntimeError(f"js: {r['exceptionDetails'].get('text')} {r['exceptionDetails'].get('exception', {}).get('description', '')}")
        return r["result"].get("value")

    def until(self, expr, timeout, what):
        end = time.time() + timeout
        last = None
        while time.time() < end:
            last = self.js(expr)
            if last and (not isinstance(last, dict) or last.get("ok")):
                return last
            self.pump(0.25)
        if isinstance(last, dict) and isinstance(last.get("s"), dict):
            last = dict(last["s"], errors=sorted(set(last["s"].get("errors", []))))
        raise AssertionError(f"timed out: {what} (last: {last})")


# the page-side probe: where the player is and what is buffered per track
STATE = """(() => { const v = document.querySelector('#video'), h = window.dubHls, r = (b) => { const o = []; for (let i = 0; i < b.length; i++) o.push([+b.start(i).toFixed(2), +b.end(i).toFixed(2)]); return o; };
  const tr = window.__dubTR || {}; const q = v.getVideoPlaybackQuality ? v.getVideoPlaybackQuality() : {};
  return {t: v.currentTime, paused: v.paused, seeking: v.seeking, rs: v.readyState, w: v.videoWidth, dur: v.duration,
          buf: r(v.buffered), audio: tr.audio || [], video: tr.video || [], track: h ? h.audioTrack : null,
          tracks: h ? h.audioTracks.map((t) => t.name) : [], frames: q.totalVideoFrames || 0,
          abytes: v.webkitAudioDecodedByteCount || 0, errors: window.__dubErr || []}; })()"""

HOOK = """(() => { const h = window.dubHls; if (!h || h.__hooked) return !!h; h.__hooked = true; window.__dubTR = {}; window.__dubErr = [];
  const r = (b) => { const o = []; for (let i = 0; i < b.length; i++) o.push([+b.start(i).toFixed(2), +b.end(i).toFixed(2)]); return o; };
  h.on(Hls.Events.BUFFER_APPENDED, (e, d) => { for (const k in d.timeRanges || {}) window.__dubTR[k] = r(d.timeRanges[k]); });
  h.on(Hls.Events.ERROR, (e, d) => { window.__dubErr.push((d.fatal ? 'FATAL ' : '') + d.type + ' ' + d.details); });
  return true; })()"""


def covers(ranges, t, slack=0.3):
    return any(s - slack <= t <= e + slack for s, e in ranges)


class Check:
    def __init__(self, a):
        self.a, self.fails = a, []
        self.cdp = CDP(a.chromium, [tuple(m.split("=", 1)) for m in a.map],
                       dict(h.split(": ", 1) for h in a.header), self.log)

    def log(self, m):
        print(m, flush=True)

    def ok(self, cond, what):
        self.log(("PASS " if cond else "FAIL ") + what)
        if not cond:
            self.fails.append(what)
        return cond

    def open(self):
        c = self.cdp
        t = c.send("Target.createTarget", {"url": "about:blank"}, session=False)["targetId"]
        c.session = c.send("Target.attachToTarget", {"targetId": t, "flatten": True}, session=False)["sessionId"]
        c.send("Runtime.enable")
        if c.maps:
            c.send("Fetch.enable", {"patterns": [{"urlPattern": src + "*"} for src, _ in c.maps]})
        c.send("Page.enable")
        # every Hls instance the page makes lands in window.dubHls (whatever app.js exposes)
        c.send("Page.addScriptToEvaluateOnNewDocument", {"source": """
          Object.defineProperty(window, 'Hls', {configurable: true, get() { return undefined; }, set(v) {
            const W = class extends v { constructor(...a) { super(...a); window.dubHls = this; } };
            Object.defineProperty(window, 'Hls', {value: W, writable: true, configurable: true}); }});"""})
        c.send("Page.navigate", {"url": self.a.url})
        c.until(f"!!document.querySelector('#job-{self.a.job} button')", 60, "the job's card on the dashboard")

    def job(self):
        return self.cdp.js(f"fetch('api/jobs/{self.a.job}', {{credentials: 'same-origin'}}).then((r) => r.json())")

    def click(self, label):
        r = self.cdp.js(f"""(() => {{ const b = [...document.querySelectorAll('#job-{self.a.job} button')].find((b) => b.textContent.startsWith({json.dumps(label)}));
            if (!b) return false; b.click(); return true; }})()""")
        if not r:
            raise AssertionError(f"no button {label!r} on job {self.a.job}")
        self.cdp.until(HOOK, 20, "hls.js attached")

    def state(self):
        return self.cdp.js(STATE)

    def settle_at(self, pos, what, tol=2.0, timeout=45):
        """After a seek/start to `pos`: the player plays from there, with
        both tracks buffered at that position and decoding."""
        c = self.cdp
        try:
            s0 = c.until(f"(() => {{ const s = {STATE}; return {{ok: !s.seeking && s.rs >= 3 && s.t >= {pos} - {tol} && s.t <= {pos} + {tol} + 2, s}}; }})()",
                         timeout, f"{what}: ready at {pos:.1f}")["s"]
        except AssertionError as e:
            self.ok(False, f"{what}: {e}")
            return None
        a0, f0 = s0["abytes"], s0["frames"]
        try:
            s1 = c.until(f"(() => {{ const s = {STATE}; return {{ok: s.t > {s0['t']} + 1.5 && s.abytes > {a0} && s.frames > {f0}, s}}; }})()",
                         30, f"{what}: playing on from {pos:.1f}")["s"]
        except AssertionError as e:
            self.ok(False, f"{what}: {e}")
            return None
        self.ok(abs(s0["t"] - pos) <= tol, f"{what}: landed at {s0['t']:.2f} (asked {pos:.2f})")
        self.ok(covers(s1["audio"], pos + 0.5) and covers(s1["video"], pos + 0.5),
                f"{what}: audio {s1['audio'][:4]} and video {s1['video'][:4]} buffered at {pos:.1f}")
        self.ok(s1["w"] > 0 and s1["frames"] > f0 and s1["abytes"] > a0,
                f"{what}: picture ({s1['w']}px, frames {f0}->{s1['frames']}) and audio decoding ({a0}->{s1['abytes']} B)")
        return s1

    def seek(self, pos, what):
        self.cdp.js(f"document.querySelector('#video').currentTime = {pos}")
        return self.settle_at(pos, what)

    def key(self, key, code=None, text=None):
        """A real key press (DevTools Input), to whatever has the focus."""
        c = self.cdp
        p = {"key": key, "code": code or key, "windowsVirtualKeyCode": {"Enter": 13, "Escape": 27}.get(key, ord(key.upper()[0]))}
        c.send("Input.dispatchKeyEvent", dict(p, type="keyDown", **({"text": text} if text else {})))
        c.send("Input.dispatchKeyEvent", dict(p, type="keyUp"))

    def markers_api(self):
        return self.cdp.js(f"fetch('api/jobs/{self.a.job}/markers', {{credentials: 'same-origin'}}).then((r) => r.json())")

    def run_markers(self, pos):
        c = self.cdp
        s = self.seek(pos, f"seek to {pos:.1f} before marking")
        if not s:
            return
        before = len(self.markers_api()["markers"])
        # Esc cancels: nothing saved
        c.js("document.activeElement && document.activeElement.blur()")
        self.key("m", "KeyM")
        c.until("!document.querySelector('#mform').hidden && document.querySelector('#video').paused", 10, "M opens the form, video paused")
        self.key("Escape")
        c.until("document.querySelector('#mform').hidden", 10, "Esc closes the form")
        self.ok(len(self.markers_api()["markers"]) == before, "Esc saved nothing")
        c.js("document.querySelector('#video').play()")
        c.until("!document.querySelector('#video').paused", 10, "playing again")
        self.key("M", "KeyM")
        st = c.until("""(() => { const f = document.querySelector('#mform'), v = document.querySelector('#video');
            return {ok: !f.hidden && v.paused && document.activeElement === document.querySelector('#mcomment'), t: v.currentTime}; })()""",
                     10, "M opens the form with the comment focused")
        t_mark = st["t"]
        c.js("(() => { const s = document.querySelector('#mtype'); s.value = 'accent'; s.dispatchEvent(new Event('change')); })()")
        c.send("Input.insertText", {"text": "accent jumps to English"})
        self.key("Enter", "Enter", "\r")
        try:
            c.until("document.querySelector('#mform').hidden && !document.querySelector('#video').paused", 15, "Enter saves, playback resumes")
            self.ok(True, "Enter saved the marker and playback resumed")
        except AssertionError as e:
            self.ok(False, str(e))
        ms = self.markers_api()["markers"]
        new = [m for m in ms if m["comment"] == "accent jumps to English"]
        self.ok(len(ms) == before + 1 and len(new) == 1 and new[0]["type"] == "accent" and abs(new[0]["player_t"] - t_mark) < 0.05,
                f"marker stored at the paused time {t_mark:.2f}: {new}")
        if not new:
            return
        mid = new[0]["id"]
        # reload: the list comes from the server
        c.send("Page.reload", {"ignoreCache": True})
        c.until(f"!!document.querySelector('#job-{self.a.job} button')", 60, "the dashboard after the reload")
        self.click("▶ play")
        row = f"document.querySelector('#mlist tr[data-id=\"{mid}\"]')"
        try:
            c.until(f"!!{row} && {row}.textContent.includes('accent jumps to English')", 20, "the marker listed after the reload")
            self.ok(True, "marker listed under the player after a reload")
        except AssertionError as e:
            self.ok(False, str(e))
            return
        self.settle_at(0.0, "player after the reload")
        c.js(f"{row}.click()")
        self.settle_at(new[0]["player_t"], f"click on the marker row seeks to {new[0]['player_t']:.1f}", tol=1.0)
        c.js(f"{row}.querySelector('button').click()")
        try:
            c.until(f"!{row}", 15, "the marker's row gone after delete")
            self.ok(True, "delete removes the row")
        except AssertionError as e:
            self.ok(False, str(e))
        self.ok(all(m["id"] != mid for m in self.markers_api()["markers"]), "delete removed it on the server")

    def run(self):
        self.open()
        j = self.job()
        chunks = [c for c in j["chunks"] if c["state"] == "mixed"]
        until = j["dubbed_until"]
        self.log(f"job {j['id']}: {j['state']}/{j['stage']}, dubbed until {until:.1f} of {j['duration']:.1f}, "
                 f"{len(chunks)}/{len(j['chunks'])} chunks mixed")
        if self.a.positions:
            positions = [float(x) for x in self.a.positions.split(",")]
        else:   # the middle of chunks 0, 1, 3, the last mixed, and 1 s into chunk 2
            pick = [0, 1, 3, len(chunks) - 1]
            positions = [round((chunks[i]["start"] + chunks[i]["end"]) / 2, 1) for i in pick if i < len(chunks)]
            if len(chunks) > 2:
                positions.append(round(chunks[2]["start"] + 1.0, 1))
        positions = [p for p in positions if p < until - 6]
        # full player
        self.click("▶ play")
        s = self.settle_at(0.0, "start of the full player")
        if s:
            self.ok(len(s["tracks"]) in (2, 3) and s["track"] == 0 and "Original" in s["tracks"],
                    f"audio tracks {s['tracks']}, dub selected first")
        for p in positions:
            self.seek(p, f"seek to {p:.1f}")
        # the audio track switch keeps the position
        if len(chunks) > 3:
            p = positions[2] if len(positions) > 2 else positions[-1]
            s = self.seek(p, f"seek to {p:.1f} before the track switch")
            if s:
                for track, name in ((1, "Original"), (0, "dub")):
                    t0 = self.state()["t"]
                    # through the dashboard's own select, the way Dave switches
                    self.cdp.js(f"(() => {{ const s = document.querySelector('#ptrack'); s.value = '{track}'; s.dispatchEvent(new Event('change')); }})()")
                    self.cdp.until(f"window.dubHls.audioTrack === {track}", 10, "track switched")
                    s2 = self.settle_at(t0, f"switch to {name} at {t0:.1f}", tol=3.0)
                    if s2:
                        self.ok(s2["track"] == track, f"{name} track active")
        if self.a.markers and positions:
            self.run_markers(positions[min(1, len(positions) - 1)])
        # sample: the newest chunk on the full player
        if self.a.sample and j.get("sample_chunk") is not None:
            sc = next(c for c in j["chunks"] if c["idx"] == j["sample_chunk"])
            self.click("▶ sample")
            s = self.settle_at(sc["start"], f"sample (chunk {sc['idx']}) starts at its first second")
            if s:
                self.ok(s["track"] == 0, "sample plays the dub track")
                end = sc["end"]
                if end - sc["start"] > 8:
                    self.cdp.js(f"document.querySelector('#video').currentTime = {end - 3}")
                try:
                    st = self.cdp.until(f"(() => {{ const s = {STATE}; return {{ok: s.paused && s.t >= {end} - 1.5, s}}; }})()",
                                        40, "sample pauses at the chunk's end")["s"]
                    self.ok(st["t"] <= end + 1.0, f"sample stopped at {st['t']:.2f} (chunk end {end:.2f})")
                except AssertionError as e:
                    self.ok(False, str(e))
        st = self.state()
        fatal = [e for e in st["errors"] if e.startswith("FATAL")]
        self.ok(not fatal, f"no fatal hls.js error (seen: {sorted(set(st['errors']))})")
        exc = [e for e in self.cdp.events if e[0] == "exception"]
        self.ok(not exc, f"no page exception ({exc[:3]})")
        self.log(f"responses by status: {self.cdp.fetched}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--chromium", required=True)
    ap.add_argument("--url", required=True)
    ap.add_argument("--job", type=int, required=True)
    ap.add_argument("--map", action="append", default=[])
    ap.add_argument("--header", action="append", default=[])
    ap.add_argument("--positions", default="")
    ap.add_argument("--sample", action="store_true")
    ap.add_argument("--markers", action="store_true")
    ap.add_argument("--expect-fail", action="store_true")
    a = ap.parse_args()
    c = Check(a)
    try:
        c.run()
    except Exception as e:
        c.ok(False, f"aborted: {type(e).__name__}: {e}")
    finally:
        c.cdp.close()
    print(f"browser check: {len(c.fails)} failed", flush=True)
    if a.expect_fail:
        sys.exit(0 if c.fails else 1)
    sys.exit(1 if c.fails else 0)


if __name__ == "__main__":
    main()
