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
With --mobile instead: the marker tool on a phone (portrait viewport,
touch emulation, real tap gestures, no keys): the Mark button is under
the video and full width, the form stays off screen until Mark; tap Mark
(pauses), Cancel; Mark, an issue chip, a comment, Save (resumes); the
one-tap chip saves at once without a comment; after a reload both are
listed, a tap on a row seeks, delete takes two taps.
With --redub (with or without --mobile): the Re-dub button and its panel
(Cancel sends nothing, a choice, what is kept and how long, the panel
survives the 5 s refresh, Start re-dubs: the job's generation goes up and
the card says "being re-dubbed"); on a phone with taps and >= 44 px targets.

Requests the page makes can be mapped to another origin (--map
https://webtor.example=http://127.0.0.1:8443, with extra --header
lines): Chromium hands each one to this script (Fetch domain), which
fetches it from the mapped origin and fulfils it, invisible to the page.
That serves the absolute https URLs of the playlists from a plain-HTTP
test vhost, a local dubd, or an ssh tunnel to som's ui.sock.

Usage: browser_check.py --chromium BIN --url URL/dub/ --job ID
       [--map FROM=TO] [--header 'K: V'] [--positions 30,250,...]
       [--sample] [--markers] [--mobile] [--expect-fail]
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
        if self.a.mobile:   # a phone in portrait (Pixel-sized), touch only
            c.send("Emulation.setDeviceMetricsOverride", {"width": 393, "height": 851, "deviceScaleFactor": 2.75, "mobile": True,
                                                          "screenOrientation": {"type": "portraitPrimary", "angle": 0}})
            c.send("Emulation.setTouchEmulationEnabled", {"enabled": True, "maxTouchPoints": 5})
            c.send("Emulation.setEmitTouchEventsForMouse", {"enabled": True, "configuration": "mobile"})
            c.send("Emulation.setUserAgentOverride", {"userAgent": "Mozilla/5.0 (Linux; Android 15; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/159.0.0.0 Mobile Safari/537.36"})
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

    def shown(self, sel):
        return self.cdp.js(f"(() => {{ const e = document.querySelector({json.dumps(sel)}); return !!e && getComputedStyle(e).display !== 'none' && e.getClientRects().length > 0; }})()")

    def run_markers(self, pos):
        c = self.cdp
        s = self.seek(pos, f"seek to {pos:.1f} before marking")
        if not s:
            return
        before = len(self.markers_api()["markers"])
        # the form is not on screen before M (its own CSS display once beat [hidden])
        self.ok(not self.shown("#mform"), "marker form not shown before M")
        # Esc cancels: nothing saved
        c.js("document.activeElement && document.activeElement.blur()")
        self.key("m", "KeyM")
        c.until("!document.querySelector('#mform').hidden && document.querySelector('#video').paused", 10, "M opens the form, video paused")
        self.ok(self.shown("#mform"), "M shows the form")
        self.key("Escape")
        c.until("document.querySelector('#mform').hidden", 10, "Esc closes the form")
        self.ok(not self.shown("#mform") and len(self.markers_api()["markers"]) == before, "Esc hides the form and saved nothing")
        c.js("document.querySelector('#video').play()")
        c.until("!document.querySelector('#video').paused", 10, "playing again")
        self.key("M", "KeyM")
        st = c.until("""(() => { const f = document.querySelector('#mform'), v = document.querySelector('#video');
            return {ok: !f.hidden && v.paused && document.activeElement === document.querySelector('#mcomment'), t: v.currentTime}; })()""",
                     10, "M opens the form with the comment focused")
        t_mark = st["t"]
        # a real mouse click on the chip; the comment keeps the keyboard
        self.mouse_click("#mtypes [data-type=\"accent\"]")
        self.ok(c.js("document.activeElement === document.querySelector('#mcomment')"), "after a click on a type the comment has the focus")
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
        row = f"document.querySelector('#mlist li[data-id=\"{mid}\"]')"
        try:
            c.until(f"!!{row} && {row}.textContent.includes('accent jumps to English')", 20, "the marker listed after the reload")
            self.ok(True, "marker listed under the player after a reload")
        except AssertionError as e:
            self.ok(False, str(e))
            return
        self.settle_at(0.0, "player after the reload")
        c.js(f"{row}.querySelector('.seek').click()")
        self.settle_at(new[0]["player_t"], f"click on the marker row seeks to {new[0]['player_t']:.1f}", tol=1.0)
        c.js(f"{row}.querySelector('.del').click()")
        self.ok(c.js(f"!!{row} && {row}.querySelector('.del').textContent === 'sure?'"), "delete asks for a second click")
        c.js(f"{row}.querySelector('.del').click()")
        try:
            c.until(f"!{row}", 15, "the marker's row gone after delete")
            self.ok(True, "delete removes the row")
        except AssertionError as e:
            self.ok(False, str(e))
        self.ok(all(m["id"] != mid for m in self.markers_api()["markers"]), "delete removed it on the server")

    def mouse_click(self, sel):
        r = self.cdp.js(f"""(() => {{ const b = document.querySelector({json.dumps(sel)}).getBoundingClientRect(); return [b.left + b.width / 2, b.top + b.height / 2]; }})()""")
        for t in ("mousePressed", "mouseReleased"):
            self.cdp.send("Input.dispatchMouseEvent", {"type": t, "x": r[0], "y": r[1], "button": "left", "clickCount": 1})
        self.cdp.pump(0.1)

    # --- phone: a portrait viewport with touch, real tap gestures, no keys
    def tap(self, sel, what):
        """A finger tap at the element's centre (scrolled into view); the
        element must be what is under the finger (not covered, on screen)."""
        r = self.cdp.js(f"""(() => {{ const e = document.querySelector({json.dumps(sel)}); if (!e) return null;
            e.scrollIntoView({{block: 'center'}}); const b = e.getBoundingClientRect(), x = b.left + b.width / 2, y = b.top + b.height / 2;
            const hit = document.elementFromPoint(x, y);
            return {{x, y, w: b.width, h: b.height, right: b.right, hit: !!hit && (hit === e || e.contains(hit))}}; }})()""")
        if not r or not r["hit"]:
            raise AssertionError(f"tap {what}: {sel} not under the finger ({r})")
        # touchStart/touchEnd: the browser's gesture detector turns it into a
        # tap (pointer, touch, click events); headless ignores synthesizeTapGesture's click
        p = [{"x": r["x"], "y": r["y"], "radiusX": 4, "radiusY": 4, "force": 1}]
        self.cdp.send("Input.dispatchTouchEvent", {"type": "touchStart", "touchPoints": p})
        self.cdp.send("Input.dispatchTouchEvent", {"type": "touchEnd", "touchPoints": []})
        self.cdp.pump(0.2)
        return r

    def run_mobile(self, pos):
        c = self.cdp
        api = lambda: self.markers_api()["markers"]
        before = {m["id"] for m in api()}
        lay = c.js("""(() => { const v = document.querySelector('#video').getBoundingClientRect(), b = document.querySelector('#mark').getBoundingClientRect();
            return {vw: innerWidth, sw: document.documentElement.scrollWidth, coarse: matchMedia('(pointer: coarse)').matches,
                    vbottom: v.bottom, btop: b.top, bw: b.width, bh: b.height, bright: b.right}; })()""")
        self.log(f"phone layout: {lay}")
        self.ok(lay["coarse"], "touch emulation: pointer is coarse")
        self.ok(lay["sw"] <= lay["vw"] + 1, f"no sideways scrolling in portrait ({lay['sw']} <= {lay['vw']})")
        self.ok(lay["btop"] >= lay["vbottom"] - 1 and lay["bright"] <= lay["vw"] and lay["bw"] >= 0.8 * lay["vw"] and lay["bh"] >= 44,
                f"Mark button under the video, full width, >= 44 px tall ({lay['bw']:.0f}x{lay['bh']:.0f} at {lay['btop']:.0f}, video ends {lay['vbottom']:.0f})")
        self.ok(not self.shown("#mform"), "marker form not shown before Mark")
        small = c.js("""[...document.querySelectorAll('#mark, #quick .chip')].filter((b) => b.getBoundingClientRect().height < 40).map((b) => b.textContent)""")
        self.ok(not small, f"tap targets >= 40 px tall (too small: {small})")
        # Mark, then Cancel: paused, nothing saved
        self.tap("#mark", "Mark")
        st = c.until("(() => { const v = document.querySelector('#video'); return {ok: !document.querySelector('#mform').hidden && v.paused, t: v.currentTime, focus: document.activeElement.id}; })()",
                     10, "tap on Mark opens the form, video paused")
        self.ok(self.shown("#mform") and st["focus"] != "mcomment", f"form shown, no keyboard popped up (focus: {st['focus']!r})")
        small = c.js("""[...document.querySelectorAll('#mtypes .chip, #msave, #mcancel, #mcomment')].filter((b) => b.getBoundingClientRect().height < 44).map((b) => b.id || b.textContent)""")
        self.ok(not small, f"form tap targets >= 44 px tall (too small: {small})")
        self.tap("#mcancel", "Cancel")
        c.until("document.querySelector('#mform').hidden", 10, "Cancel closes the form")
        self.ok({m["id"] for m in api()} == before, "Cancel saved nothing")
        c.js("document.querySelector('#video').play()")
        if not self.seek(pos, f"phone: seek to {pos:.1f} before marking"):
            return
        # Mark, a type, a comment, Save: playback resumes
        self.tap("#mark", "Mark")
        t_mark = c.until("(() => { const v = document.querySelector('#video'); return {ok: !document.querySelector('#mform').hidden && v.paused, t: v.currentTime}; })()",
                         10, "tap on Mark opens the form")["t"]
        self.tap("#mtypes [data-type=\"timing\"]", "the timing chip")
        self.ok(c.js("document.querySelector('#mtypes [data-type=\"timing\"]').getAttribute('aria-pressed') === 'true'"), "timing chip selected")
        self.tap("#mcomment", "the comment")
        c.send("Input.insertText", {"text": "lips move, no voice yet"})
        self.tap("#msave", "Save")
        try:
            c.until("document.querySelector('#mform').hidden && !document.querySelector('#video').paused", 15, "Save closes the form, playback resumes")
            self.ok(True, "Save saved and playback resumed")
        except AssertionError as e:
            self.ok(False, str(e))
        new = [m for m in api() if m["id"] not in before]
        self.ok(len(new) == 1 and new[0]["type"] == "timing" and new[0]["comment"] == "lips move, no voice yet" and abs(new[0]["player_t"] - t_mark) < 0.05,
                f"marker stored at the paused time {t_mark:.2f}: {new}")
        if len(new) != 1:
            return
        saved = new[0]
        # one tap on an issue chip: saved at once, no comment, playback goes on
        t0 = c.js("document.querySelector('#video').currentTime")
        self.tap("#quick [data-type=\"missing voice\"]", "the one-tap chip")
        try:
            c.until(f"fetch('api/jobs/{self.a.job}/markers').then((r) => r.json()).then((d) => d.markers.length === {len(before) + 2})", 10, "one-tap marker saved")
        except AssertionError as e:
            self.ok(False, str(e))
        quick = [m for m in api() if m["id"] not in before and m["id"] != saved["id"]]
        t1 = c.js("document.querySelector('#video').currentTime")
        self.ok(len(quick) == 1 and quick[0]["type"] == "missing voice" and quick[0]["comment"] == "" and t0 - 0.1 <= quick[0]["player_t"] <= t1 + 0.1,
                f"one-tap chip saved 'missing voice' at {t0:.2f}..{t1:.2f}: {quick}")
        self.ok(not c.js("document.querySelector('#video').paused") and not self.shown("#mform"), "one-tap chip: no form, still playing")
        self.ok("saved: missing voice" in c.js("document.querySelector('#mnote').textContent"), "one-tap chip confirms on screen")
        # reload, the list, tap a row to seek, delete with two taps
        c.send("Page.reload", {"ignoreCache": True})
        c.until(f"!!document.querySelector('#job-{self.a.job} button')", 60, "the dashboard after the reload")
        self.click("▶ play")
        row = lambda m: f"#mlist li[data-id=\"{m['id']}\"]"
        try:
            c.until(f"!!document.querySelector('{row(saved)}') && !!document.querySelector('{row(quick[0]) if quick else row(saved)}')", 20, "both markers listed after the reload")
            self.ok(True, "markers listed under the player after a reload")
        except AssertionError as e:
            self.ok(False, str(e))
            return
        self.settle_at(0.0, "phone player after the reload")
        self.tap(row(saved) + " .seek", "the marker row")
        self.settle_at(saved["player_t"], f"tap on the marker row seeks to {saved['player_t']:.1f}", tol=1.0)
        for m in [saved] + quick:
            self.tap(row(m) + " .del", "delete")
            self.ok(c.js(f"document.querySelector('{row(m)} .del').textContent") == "sure?", f"first tap on delete asks (marker {m['id']})")
            self.tap(row(m) + " .del", "delete, sure")
            try:
                c.until(f"!document.querySelector('{row(m)}')", 15, "row gone after delete")
            except AssertionError as e:
                self.ok(False, str(e))
        self.ok({m["id"] for m in api()} == before, "tap delete removed them on the server")

    def run_redub(self):
        """The Re-dub button and its panel: Cancel sends nothing; a choice,
        the text says what is kept and how long, Start re-dubs (the API's
        generation goes up, `from` as chosen) and the card says so. On a
        phone: taps, targets >= 44 px, no sideways scrolling."""
        c, sel = self.cdp, f"#job-{self.a.job}"
        j0 = self.job()
        mobile = self.a.mobile
        frm = "translate" if mobile else "voice"

        def press(s, what):
            if mobile:
                return self.tap(s, what)
            c.until(f"!!document.querySelector({json.dumps(s)})", 15, what)
            c.js(f"document.querySelector({json.dumps(s)}).scrollIntoView({{block: 'center'}})")
            self.mouse_click(s)
        press(f"{sel} button.redub", "the Re-dub button")
        c.until(f"!!document.querySelector('{sel} .redub-panel')", 15, "Re-dub opens its panel")
        txt = c.js(f"document.querySelector('{sel} .redub-panel').textContent")
        self.ok("Kept:" in txt and "transcript" in txt and "marker" in txt and "GPU time: about" in txt,
                f"the panel says what is kept and how long: {txt[:300]!r}")
        if mobile:
            lay = c.js(f"""(() => {{ const p = document.querySelector('{sel} .redub-panel');
                const small = [...p.querySelectorAll('button')].filter((b) => b.getBoundingClientRect().height < 44).map((b) => b.textContent);
                return {{small, sw: document.documentElement.scrollWidth, vw: innerWidth, coarse: matchMedia('(pointer: coarse)').matches,
                        btn: document.querySelector('{sel} button.redub').getBoundingClientRect().height}}; }})()""")
            self.ok(lay["coarse"] and not lay["small"] and lay["btn"] >= 44, f"phone: panel tap targets >= 44 px ({lay})")
            self.ok(lay["sw"] <= lay["vw"] + 1, f"phone: no sideways scrolling ({lay['sw']} <= {lay['vw']})")
        else:
            # Cancel: nothing sent
            press(f"{sel} .redub-cancel", "Cancel")
            c.until(f"!document.querySelector('{sel} .redub-panel')", 15, "Cancel closes the panel")
            c.pump(1.0)
            self.ok(self.job()["generation"] == j0["generation"], "Cancel started nothing")
            press(f"{sel} button.redub", "the Re-dub button again")
            c.until(f"!!document.querySelector('{sel} .redub-panel')", 15, "the panel again")
        press(f"{sel} .redub-from[data-from=\"{frm}\"]", f"the {frm} choice")
        try:
            c.until(f"document.querySelector('{sel} .redub-from[data-from=\"{frm}\"]').getAttribute('aria-pressed') === 'true'", 10, f"{frm} chosen")
            self.ok(True, f"choice '{frm}' selected")
        except AssertionError as e:
            self.ok(False, str(e))
        if frm == "translate":
            self.ok("the translation" in c.js(f"document.querySelector('{sel} .redub-panel').textContent"), "the text names the translation")
        # the 5 s refresh redraws the card: the panel stays open with the choice
        c.pump(5.5)
        self.ok(c.js(f"!!document.querySelector('{sel} .redub-from[data-from=\"{frm}\"][aria-pressed=\"true\"]')"),
                "the panel and its choice survive the dashboard's refresh")
        press(f"{sel} .redub-go", "Start re-dub")
        try:
            c.until(f"!document.querySelector('{sel} .redub-panel')", 20, "Start closes the panel")
            j = c.until(f"fetch('api/jobs/{self.a.job}').then((r) => r.json()).then((j) => ({{ok: j.generation === {j0['generation'] + 1}, j}}))",
                        20, "the re-dub started")["j"]
            self.ok(j["redub"]["from"] == frm and j["redub"]["active"], f"re-dub {j['generation']} from {j['redub']['from']}")
            c.until(f"document.querySelector('{sel}').textContent.includes('being re-dubbed')", 15, "the card says it is being re-dubbed")
            self.ok(True, "the card says 'being re-dubbed'")
        except AssertionError as e:
            self.ok(False, str(e))

    def run(self):
        self.open()
        if self.a.redub:
            self.run_redub()
            return self.final()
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
        if self.a.mobile:
            self.click("▶ play")
            if self.settle_at(0.0, "phone: start of the full player") and positions:
                self.run_mobile(positions[min(1, len(positions) - 1)])
            return self.final()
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
        self.final()

    def final(self):
        st = self.state() if self.cdp.js("!!document.querySelector('#video')") else {"errors": []}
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
    ap.add_argument("--mobile", action="store_true")
    ap.add_argument("--redub", action="store_true")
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
