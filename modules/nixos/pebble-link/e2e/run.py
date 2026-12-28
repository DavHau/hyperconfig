"""End-to-end test: the release APK on an emulated phone, an emulated Pebble Time 2, our nginx rules
and daemon, all driven through pebblectl.

Not covered, because the emulated phone reaches the watch by TCP (libpebble3's QemuTransport):
Bluetooth pairing, bonding, GATT, PPoG and the radio. Everything above the byte stream is the real code.
"""

import argparse
import concurrent.futures
import json
import math
import os
import re
import shutil
import signal
import socket
import struct
import subprocess
import sys
import threading
import time
import zipfile
from pathlib import Path

PKG = "com.davhau.pebblelink"
SERVICE = f"{PKG}/com.davhau.pebblelink.LinkService"
E = os.environ
SDK = Path(E["ANDROID_SDK"])
IMAGE = Path("system-images/android-36/google_apis/x86_64")
# E2E_PORTS=10 lets a second run live next to the first one.
OFFSET = int(E.get("E2E_PORTS", 0))
TLS_PORT, WATCH_PORT, EMU_PORT, ADB_PORT = 18443 + OFFSET, 18444 + OFFSET, 5680 - OFFSET, 15037 + OFFSET

# What the parent runs once on the real phone, besides installing the APK (README.md).
GRANTS = [
    f"pm grant {PKG} android.permission.BLUETOOTH_CONNECT",
    f"pm grant {PKG} android.permission.BLUETOOTH_SCAN",
    f"pm grant {PKG} android.permission.ACCESS_FINE_LOCATION",
    f"pm grant {PKG} android.permission.ACCESS_BACKGROUND_LOCATION",
    f"pm grant {PKG} android.permission.POST_NOTIFICATIONS",
    f"dumpsys deviceidle whitelist +{PKG}",
    f"cmd appops set {PKG} REQUEST_INSTALL_PACKAGES allow",
    f"cmd notification allow_listener {PKG}/io.rebble.libpebblecommon.notification.LibPebbleNotificationListener",
    f"pm grant {PKG} android.permission.health.WRITE_STEPS",
    f"pm grant {PKG} android.permission.health.WRITE_HEART_RATE",
    f"pm grant {PKG} android.permission.health.WRITE_SLEEP",
    f"pm grant {PKG} android.permission.health.WRITE_EXERCISE",
    f"pm grant {PKG} android.permission.health.WRITE_EXERCISE_ROUTE",
    f"pm grant {PKG} android.permission.health.WRITE_HEART_RATE_VARIABILITY",
    f"pm grant {PKG} android.permission.health.WRITE_ACTIVE_CALORIES_BURNED",
    f"pm grant {PKG} android.permission.health.WRITE_TOTAL_CALORIES_BURNED",
]


def sh(*cmd, check=True, timeout=300, **kw):
    r = subprocess.run([str(c) for c in cmd], capture_output=True, text=True, timeout=timeout, **kw)
    if check and r.returncode:
        raise RuntimeError(f"{' '.join(map(str, cmd))[:300]}: exit {r.returncode}\n{r.stdout[-2000:]}{r.stderr[-2000:]}")
    return r


def until(what, seconds, probe):
    end = time.monotonic() + seconds
    last = None
    while time.monotonic() < end:
        try:
            value = probe()
            if value:
                return value
        except (AssertionError, RuntimeError, OSError, subprocess.TimeoutExpired, json.JSONDecodeError) as e:
            last = e
        time.sleep(0.5)
    raise RuntimeError(f"timed out after {seconds} s: {what} ({last})")


class Env:
    def __init__(self, a):
        self.a = a
        self.dir = Path(a.state)
        self.dir.mkdir(parents=True, exist_ok=True)
        self.children = []
        self.env = {
            **E, "HOME": str(self.dir), "ANDROID_HOME": str(SDK), "ANDROID_SDK_ROOT": str(SDK),
            "ANDROID_USER_HOME": str(self.dir / "android"), "ANDROID_AVD_HOME": str(self.dir / "avd"),
            "ANDROID_ADB_SERVER_PORT": str(ADB_PORT), "PEBBLE_EMU_STATE": str(self.dir / "watch"),
            "PEBBLE_EMU_PORT_BASE": str(WATCH_PORT), "PEBBLE_LINK_SOCKET": str(self.dir / "ctl/sock"),
        }

    def spawn(self, name, *cmd):
        with open(self.dir / f"{name}.log", "ab") as log:
            p = subprocess.Popen([str(c) for c in cmd], stdout=log, stderr=log, env=self.env, cwd=self.dir)
        self.children.append((name, p))
        return p

    def adb(self, *args, **kw):
        return sh(SDK / "platform-tools/adb", "-s", f"emulator-{EMU_PORT}", *args, env=self.env, **kw).stdout

    def shell(self, command, **kw):
        return self.adb("shell", command, **kw).strip()

    def watch(self, *args, **kw):
        return sh("pebble-emu", *args, env=self.env, **kw).stdout

    def ctl(self, *args, fail=False, timeout=400, wait=60):
        """wait None: pebblectl's own limit, short for an emulated phone that was just restarted."""
        r = sh(sys.executable, E["PEBBLECTL"], *(["--wait", str(wait)] if wait else []), *args, env=self.env, check=not fail, timeout=timeout)
        if fail:
            assert r.returncode, f"{args} should have failed: {r.stdout}"
            return r.stderr.strip()
        return json.loads(r.stdout)

    def declared(self, *args, code=0):
        """plan, apply or reapply, which report in JSON and through their exit code."""
        r = sh(sys.executable, E["PEBBLECTL"], "--wait", "60", *args, env=self.env, check=False, timeout=900)
        assert r.returncode == code, f"{args}: exit {r.returncode}, not {code}: {r.stdout}{r.stderr}"
        out = json.loads(r.stdout)
        return {i["item"]: i["action"] for i in out["items"]} if "items" in out else out

    # --- setup

    def tls(self):
        sh("openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-days", "30",
           "-subj", "/CN=pebble-link", "-keyout", self.dir / "tls.key", "-out", self.dir / "tls.crt")

    def nginx_start(self):
        (self.dir / "nginx.conf").write_text(f"""
daemon off; pid {self.dir}/nginx.pid; error_log stderr info;
events {{}}
http {{
  access_log off;
  client_body_temp_path {self.dir}/b; proxy_temp_path {self.dir}/p; fastcgi_temp_path {self.dir}/f; uwsgi_temp_path {self.dir}/u; scgi_temp_path {self.dir}/s;
  map $http_upgrade $pebble_link_connection {{ default upgrade; "" close; }}
  upstream pebble-link {{ server unix:{self.dir}/phone/sock; }}
  server {{
    listen 127.0.0.1:{TLS_PORT} ssl;
    ssl_certificate {self.dir}/tls.crt; ssl_certificate_key {self.dir}/tls.key;
    ssl_protocols TLSv1.3; ssl_verify_client optional_no_ca;
    location / {{ include {E["PROXY_CONF"]}; }}
  }}
}}
""")
        return self.spawn("nginx", "nginx", "-e", "stderr", "-p", self.dir, "-c", self.dir / "nginx.conf")

    def linkd_start(self, host="10.0.2.2"):
        for d in ("phone", "ctl", "linkd"):
            (self.dir / d).mkdir(exist_ok=True)
        return self.spawn("linkd", sys.executable, E["PEBBLE_LINKD"], "--state", self.dir / "linkd", "--host", host,
                          "--phone-socket", self.dir / "phone/sock", "--control-socket", self.dir / "ctl/sock",
                          "--voice-socket", self.dir / "voice.sock")

    def apk(self, host="10.0.2.2", out="app.apk"):
        config = {"host": host, "port": TLS_PORT, "certificates": [(self.dir / "tls.crt").read_text()]}
        sh(E["STAMP_APK"], self.a.apk, self.dir / "unsigned.apk", input=json.dumps(config))
        ks = self.dir / "test.p12"
        if not ks.exists():
            sh("keytool", "-genkeypair", "-keystore", ks, "-storetype", "PKCS12", "-storepass", "testtest", "-alias", "hermes",
               "-keyalg", "EC", "-groupname", "secp256r1", "-validity", "100", "-dname", "CN=e2e")
        sh("apksigner", "sign", "--ks", ks, "--ks-pass", "pass:testtest", "--ks-key-alias", "hermes", "--out", self.dir / out, self.dir / "unsigned.apk")
        return self.dir / out

    def phone_start(self, fresh=True):
        avd = self.dir / "avd/e2e.avd"
        if fresh:
            shutil.rmtree(self.dir / "avd", ignore_errors=True)
            avd.mkdir(parents=True)
            (self.dir / "android").mkdir(exist_ok=True)
            (self.dir / "avd/e2e.ini").write_text(f"avd.ini.encoding=UTF-8\npath={avd}\ntarget=android-36\n")
            (avd / "config.ini").write_text("\n".join([
                "abi.type=x86_64", "hw.cpu.arch=x86_64", f"image.sysdir.1={IMAGE}/", "tag.id=google_apis", "hw.cpu.ncore=4",
                "hw.ramSize=3072", "vm.heapSize=512", "disk.dataPartition.size=6G", "hw.lcd.width=720", "hw.lcd.height=1280",
                "hw.lcd.density=320", "hw.keyboard=yes", "hw.gpu.enabled=yes", "hw.gpu.mode=swiftshader_indirect", "hw.audioInput=no",
                "hw.audioOutput=no", "hw.camera.back=none", "hw.camera.front=none", "PlayStore.enabled=false", "",
            ]))
        # Google's emulator now and then dies of SIGSEGV in its first second, before Android runs.
        for _ in range(4):
            self.phone = self.spawn("phone", SDK / "emulator/emulator", "-avd", "e2e", "-no-window", "-no-audio", "-no-boot-anim", "-no-snapshot",
                                    "-gpu", "swiftshader_indirect", "-port", EMU_PORT, "-no-metrics", "-accel", "on")
            try:
                code = self.phone.wait(10)
            except subprocess.TimeoutExpired:
                break
            self.children.pop()
            print(f"     the Android emulator died at launch with {code}, starting it again", flush=True)
        self.booted()

    def booted(self):
        def up():
            if self.phone.poll() is not None:
                sys.exit(f"the Android emulator died with {self.phone.returncode}, see phone.log")
            return self.shell("getprop sys.boot_completed", timeout=10) == "1"

        until("phone boot", 300, up)
        until("package manager", 60, lambda: "package:android" in self.shell("pm list packages android", timeout=20))

    def tether(self):
        """The watch over adb, not the phone's network: like Bluetooth, it stays when the network goes."""
        self.adb("reverse", f"tcp:{WATCH_PORT + 1}", f"tcp:{WATCH_PORT + 1}")

    def drop_watch(self):
        """End the watch's connection as a radio would: QEMU keeps its socket open while the watch reboots."""
        sh(SDK / "platform-tools/adb", "kill-server", env=self.env, check=False)
        until("adb back", 60, lambda: self.shell("echo up", timeout=10) == "up")
        self.tether()

    def watch_start(self, fresh=True):
        self.spawn("watch", "pebble-emu", "run", *(["--fresh"] if fresh else []), "--images", E["WATCH_IMAGES"])
        self.watch("wait", "--timeout", "120")

    def watch_restart(self, fresh):
        """The watch restarts; fresh: as after a factory reset."""
        name, p = next(c for c in self.children if c[0] == "watch")
        p.terminate()
        p.wait(20)
        self.children.remove((name, p))
        before = max(w["lastConnected"] for w in self.ctl("status")["watches"])
        self.watch_start(fresh)
        self.drop_watch()
        until("watch back", 240, lambda: (s := self.connected()) and s["watches"][0]["lastConnected"] > before)

    def close(self):
        for _, p in reversed(self.children):
            p.terminate()
        for _, p in self.children:
            try:
                p.wait(10)
            except subprocess.TimeoutExpired:
                p.kill()
        sh(SDK / "platform-tools/adb", "kill-server", env=self.env, check=False)

    # --- state

    def connected(self):
        s = self.ctl("status")
        return s if any(w["state"] == "connected" for w in s["watches"]) else None

    def background(self):
        self.shell("input keyevent KEYCODE_HOME")
        until("app in background", 20, lambda: PKG not in self.shell("dumpsys activity activities | grep -E 'ResumedActivity'", check=False))

    def same_picture(self, name):
        """pebblectl's screenshot against the frame buffer of the emulated watch."""
        from PIL import Image

        def shot():
            ours, theirs = self.dir / f"{name}.png", self.dir / f"{name}-watch.png"
            self.ctl("screenshot", str(ours))
            self.watch("screenshot", str(theirs))
            a, b = Image.open(ours).convert("RGB"), Image.open(theirs).convert("RGB")
            assert a.size == b.size, (a.size, b.size)
            # The watch corrects colours for its display, the picture from the app does not: compare shapes.
            pa, pb = list(a.get_flattened_data()), list(b.get_flattened_data())
            maps = {}
            for x, y in zip(pa, pb):
                maps.setdefault(x, {}).setdefault(y, 0)
                maps[x][y] += 1
            agree = sum(max(m.values()) for m in maps.values()) / len(pa)
            return agree if agree > 0.97 and len(maps) > 1 else None

        # The minute can change between the two pictures: try again.
        return until(f"equal pictures {name}", 60, shot)


def test(e):
    results = []

    def step(name, fn):
        t = time.monotonic()
        value = fn()
        results.append(name)
        print(f"ok   {name} ({time.monotonic() - t:.1f} s){'' if value is None else f': {value}'}", flush=True)

    def commands(tag):
        """The five things the agent must always be able to do."""
        n = int(time.time()) % 50 + 5
        info = e.ctl("install", E["TEST_PBW"])
        assert info["running"], info
        other = next(x for x in e.ctl("apps") if x["type"] == "watchface" and x["uuid"] != info["uuid"])
        e.ctl("face", other["uuid"])
        assert e.ctl("status")["activeFace"]["uuid"] == other["uuid"]
        e.ctl("face", info["uuid"])
        s = e.ctl("settings", f"lightTimeoutMs={n * 100 + 3000}")
        assert s["onWatch"], s
        e.watch("heart-rate", str(60 + n))
        h = e.ctl("health", str(e.dir / f"health-{tag}.jsonl"))
        agree = e.same_picture(tag)
        return f"{info['name']} active, setting on the watch, health synced={h['synced']}, picture {agree:.1%} equal"

    def install():
        e.adb("install", "-r", e.apk(), timeout=600)
        for g in GRANTS:
            # As after an update of the app: workout() grants these later
            if e.a.workout and "CALORIES" in g:
                continue
            out = e.shell(g, check=False)
            if "xception" in out or "rror" in out:
                print("     grant:", g, "->", out.splitlines()[0])
        # The first start of an installed app has to come from outside; later ones are its own.
        e.shell(f"monkey -p {PKG} -c android.intent.category.LAUNCHER 1")

    def approve():
        text = until("link service", 60, lambda: (t := e.shell(f"dumpsys activity service {SERVICE}")) and "key: " in t and t)
        key = re.search(r"key: ([0-9a-f]{64})", text)[1]
        until("pending key", 60, lambda: key in e.ctl("devices")["pending"])
        # Only the state: key and nonce are random and may contain it
        assert "403" not in re.search(r"state: (.*)", text)[1]
        e.ctl("approve", key, "--name", "e2e")
        until("connected", 60, lambda: e.ctl("devices")["connected"])

    def strangers():
        url = f"https://127.0.0.1:{TLS_PORT}/v1/link"
        base = ["curl", "-sk", "-o", "/dev/null", "-w", "%{http_code}"]
        assert sh(*base, url).stdout == "403"
        assert sh(*base, "--cert", e.dir / "tls.crt", "--key", e.dir / "tls.key", url).stdout == "403"
        assert sh(*base, "-H", "X-Client-Cert: x", url).stdout == "403"
        # nothing on the phone listens for commands
        assert "9000" not in e.shell("ss -ltn || netstat -ltn")

    def pair():
        e.tether()
        w = e.ctl("add-emulator", f"127.0.0.1:{WATCH_PORT + 1}")
        assert w["state"] == "connected", w
        return f"{w['name']} {w['firmware']}, battery {w['battery']}"

    def killed():
        pid = e.shell(f"pidof {PKG}")
        e.shell(f"kill -9 {pid}")
        until("new process", 120, lambda: (p := e.shell(f"pidof {PKG}", check=False)) and p != pid)
        until("watch back", 240, e.connected)
        return commands("killed")

    def reboot():
        e.adb("reboot")
        time.sleep(1)
        until("going down", 60, lambda: e.shell("getprop sys.boot_completed", check=False, timeout=10) != "1")
        e.booted()
        t = time.monotonic()
        until("link back", 300, lambda: e.ctl("devices")["connected"])
        back = time.monotonic() - t
        e.adb("root", check=False)
        until("adb root", 60, lambda: e.shell("id -u") == "0")
        e.tether()
        until("watch back", 300, e.connected)
        assert PKG not in e.shell("dumpsys activity activities | grep -E 'ResumedActivity'", check=False), "an activity was opened"
        return f"link back {back:.0f} s after boot; " + commands("reboot")

    def doze():
        e.shell("dumpsys battery unplug; input keyevent KEYCODE_SLEEP")
        e.shell("dumpsys deviceidle enable; dumpsys deviceidle force-idle deep")
        assert e.shell("dumpsys deviceidle get deep") == "IDLE"
        try:
            out = commands("doze")
            assert e.ctl("status")["phone"]["dozing"], "the phone was not dozing"
            return out
        finally:
            e.shell("dumpsys deviceidle unforce; dumpsys battery reset; input keyevent KEYCODE_WAKEUP")

    def network():
        e.shell("svc wifi disable; svc data disable")
        until("phone offline", 30, lambda: sh(SDK / "platform-tools/adb", "-s", f"emulator-{EMU_PORT}", "shell", "ping -c1 -W1 10.0.2.2", env=e.env, check=False).returncode)
        err = e.ctl("status", fail=True, wait=None, timeout=20)
        assert "not connected" in err or "does not answer" in err, err
        e.shell("svc wifi enable; svc data enable")
        t = time.monotonic()
        until("link back", 300, lambda: e.ctl("devices")["connected"] and e.connected())
        return f"back after {time.monotonic() - t:.0f} s; " + commands("network")

    def servers():
        name, p = next(c for c in e.children if c[0] == "linkd")
        p.terminate()
        p.wait(20)
        e.children.remove((name, p))
        e.linkd_start()
        until("link back", 360, lambda: e.ctl("devices")["connected"] and e.connected())

    def stop(name):
        _, p = child = next(c for c in e.children if c[0] == name)
        p.terminate()
        p.wait(20)
        e.children.remove(child)

    def reconnect():
        """How long the phone needs once the server is back. Every case is measured before one fails the test."""
        def nap(seconds):
            end = time.monotonic() + seconds
            while time.monotonic() < end:
                time.sleep(min(1, max(0, end - time.monotonic())))

        def back(limit=400):
            t = time.monotonic()
            until("link back", limit, lambda: e.ctl("devices")["connected"])
            return time.monotonic() - t

        def fresh():
            """A new app process: each case starts with the whole allowance (Retry.kt)."""
            pid = e.shell(f"pidof {PKG}")
            e.shell(f"kill -9 {pid}")
            until("new process", 180, lambda: (p := e.shell(f"pidof {PKG}", check=False)) and p != pid)
            until("connected", 60, lambda: "state: connected" in e.shell(f"dumpsys activity service {SERVICE}"))
            # Longer than Android's limit for a service that keeps dying
            nap(65)

        def held():
            return any("WAKE_LOCK" in x and "pebble-link:reconnect" in x for x in e.shell("dumpsys power").splitlines())

        kept = []

        def restart(down):
            stop("linkd")
            if down > 60:
                nap(60)
                kept.append(held())
            nap(down - 60 if down > 60 else down)
            e.linkd_start()
            return back()

        def reboot_server():
            """nginx too, and no answer at all from the host for most of it."""
            rule = f"OUTPUT -d 10.0.2.2 -p tcp --dport {TLS_PORT} -j DROP"
            stop("linkd")
            stop("nginx")
            e.shell(f"iptables -I {rule}")
            nap(110)
            e.linkd_start()
            e.nginx_start()
            e.shell(f"iptables -D {rule}")
            return back()

        def asleep():
            """Doze's rules for apps. The emulator's CPU never sleeps: that the app keeps it awake shows in `kept`."""
            e.shell("dumpsys battery unplug; input keyevent KEYCODE_SLEEP; dumpsys deviceidle enable; dumpsys deviceidle force-idle deep")
            assert e.shell("dumpsys deviceidle get deep") == "IDLE"
            try:
                return restart(160)
            finally:
                e.shell("dumpsys deviceidle unforce; dumpsys battery reset; input keyevent KEYCODE_WAKEUP")

        # 160 s: the deploy of 2026-12-28. After 120 s a doubling delay looks good, its next attempt is due then.
        cases = [("restart, 1.5 s", lambda: restart(1.5), 3), ("away for 160 s", lambda: restart(160), 3),
                 ("host rebooted", reboot_server, 2), ("160 s in doze", asleep, 1)]
        times = {}
        for name, case, runs in cases:
            for _ in range(runs):
                fresh()
                times.setdefault(name, []).append(round(case(), 1))
                print(f"     {name}: {times[name][-1]} s", flush=True)

        slow = {k: v for k, v in times.items() if max(v) > 8}
        assert not slow, f"too slow: {slow}; all: {times}"
        assert all(kept), f"the phone could sleep in an outage's first minutes: {kept}"

        # A long outage: the attempts become rare and nothing keeps the phone awake.
        fresh()
        log = e.dir / "nginx.log"
        attempts = lambda: log.read_text(errors="replace").count("while connecting to upstream")
        stop("linkd")
        nap(360)
        before, locks = attempts(), 0
        for _ in range(20):
            nap(30)
            locks += held()
        late = attempts() - before
        e.shell("svc wifi disable; svc data disable")
        until("phone offline", 30, lambda: "state: connected" not in e.shell(f"dumpsys activity service {SERVICE}")
              and not e.shell("ip route get 10.0.2.2 2>/dev/null | grep -v unreachable", check=False))
        e.linkd_start()
        # The new network brings one attempt: it must not come before the server listens.
        until("server up", 30, lambda: e.ctl("devices"))
        e.shell("svc wifi enable; svc data enable")
        times["new network after a long outage"] = [round(back(), 1)]
        print(f"     long outage: {late} attempts in minutes 6 to 16, awake in {locks} of 20 looks, {times}", flush=True)
        assert late <= 5 and not locks and times["new network after a long outage"][0] <= 15, (late, locks, times)
        return str(times)

    def update():
        before = e.shell(f"pidof {PKG}")
        out = e.ctl("update-app", str(e.dir / "app.apk"))
        assert out["outcome"] in ("installed", "restarted"), out
        until("new process", 60, lambda: (p := e.shell(f"pidof {PKG}", check=False)) and p != before)
        until("watch back", 240, e.connected)
        assert PKG not in e.shell("dumpsys activity activities | grep -E 'ResumedActivity'", check=False), "an activity was opened"
        return out["outcome"]

    def another_host():
        """Another person's app, same id and key: the server doesn't send it, and the phone doesn't install it."""
        other = str(e.apk("other.example", "other.apk"))
        pid = e.shell(f"pidof {PKG}")
        assert "belongs to 'other.example'" in e.ctl("update-app", other, fail=True)
        # A server that takes it for its own, so that only the phone is left to refuse
        stop("linkd")
        e.linkd_start("other.example")
        until("link back", 240, e.connected)
        err = e.ctl("update-app", other, fail=True)
        assert "the APK belongs to other.example, this app to 10.0.2.2" in err, err
        stop("linkd")
        e.linkd_start()
        until("link back", 240, e.connected)
        assert e.shell(f"pidof {PKG}") == pid, "the app was restarted"

    def refusals():
        # An official bundle relabelled as a recovery image; the original is for the real board.
        recovery = e.dir / "recovery.pbz"
        with zipfile.ZipFile(E["OTHER_PBZ"]) as src, zipfile.ZipFile(recovery, "w") as dst:
            for n in src.namelist():
                data = src.read(n)
                if n.endswith("manifest.json"):
                    m = json.loads(data)
                    m["firmware"]["type"] = "recovery"
                    data = json.dumps(m).encode()
                dst.writestr(n, data)
        for file, reason in ((recovery, "recovery"), (E["OTHER_PBZ"], "built for")):
            err = e.ctl("flash", str(file), fail=True)
            assert reason in err, err
        assert "refused endpoint" in e.ctl("protocol", "0001beef01", fail=True)
        assert "not one of" in e.ctl("settings", "clock24h=maybe", fail=True)

    def flash():
        """A bundle for the emulated board through the app's checks and the whole transfer.

        The emulator has no bootloader, so nothing boots the new image: the test ends where the
        watch has taken every byte, and the app must then notice that the version did not change.
        """
        fw, res = b"\x5a" * 300_000, b"\xa5" * 100_000

        def crc(data):  # the STM32 CRC of put_bytes: 32-bit little-endian words
            c = 0xFFFFFFFF
            data += b"\0" * (-len(data) % 4)
            for i in range(0, len(data), 4):
                c ^= int.from_bytes(data[i:i + 4], "little")
                for _ in range(32):
                    c = (c << 1 ^ 0x04C11DB7) & 0xFFFFFFFF if c & 0x80000000 else c << 1
            return c

        path = e.dir / "test.pbz"
        with zipfile.ZipFile(path, "w") as z:
            z.writestr("manifest.json", json.dumps({
                "manifestVersion": 2, "generatedAt": 1, "generatedBy": "e2e", "debug": {}, "type": "firmware",
                "firmware": {"name": "fw.bin", "type": "normal", "timestamp": 1, "commit": "e2e", "hwrev": "qemu_emery",
                             "size": len(fw), "crc": crc(fw), "versionTag": "v99.0.0"},
                "resources": {"name": "res.pbpack", "timestamp": 1, "size": len(res), "crc": crc(res)},
            }))
            z.writestr("fw.bin", fw)
            z.writestr("res.pbpack", res)
        before = e.connected()["watches"][0]["lastConnected"]
        console = e.dir / "watch/console.log"
        boots = lambda: console.read_text(errors="replace").count("Starting Launcher")
        booted = boots()

        def reboot_drops_the_link():
            until("watch reboot", 300, lambda: boots() > booted)
            e.drop_watch()

        with concurrent.futures.ThreadPoolExecutor(1) as pool:
            dropped = pool.submit(reboot_drops_the_link)
            err = e.ctl("flash", str(path), fail=True, timeout=900)
            dropped.result()
        assert "95 %" in err or "100 %" in err, err
        assert "not v99.0.0" in err or "did not reconnect" in err, err
        until("new connection", 240, lambda: (s := e.connected()) and s["watches"][0]["lastConnected"] > before)
        return err.splitlines()[-1]

    def settings():
        rows = e.ctl("settings")
        assert e.ctl("settings", "clock24h=true", "dndWeekdaySchedule=22:00-07:00", "lightColor=#ff0000")["onWatch"]
        assert e.ctl("settings", "speakerVolume=hex:32")["onWatch"]
        return f"{len(rows)} settings"

    def health():
        # Factory state measures nothing: tracking first, as Dave's watch has it on already.
        e.ctl("health-settings", "trackingEnabled=true", "hrmEnabled=true", "heightMm=1800", "weightDag=7500", "ageYears=35")
        e.watch("health", "steps", "4321")
        e.watch("heart-rate", "72")
        state = e.ctl("health-connect", "on")
        assert state["permission"] and state["enabled"], state

    def health_connect():
        # The test firmware's demo app logs 15 minutes of steps and heart rate and one session of each kind.
        until("tracking on the watch", 60, lambda: "Activity tracking started" in (e.dir / "watch/console.log").read_text(errors="replace"))
        time.sleep(1)
        e.ctl("protocol", "001100340160206d97818b4f4287ae48fde623608d")

        def exported():
            path = e.ctl("health", str(e.dir / "health.jsonl"))["file"]
            lines = [json.loads(x) for x in open(path)]
            # The sessions come on their own, sometimes just after the minutes
            there = sum(x.get("steps", 0) for x in lines if x["type"] == "minute") >= 105 and \
                {"Sleep", "DeepSleep", "Walk", "Run"} <= {x.get("kind") for x in lines}
            return lines if there else None

        lines = until("records on the phone", 60, exported)
        minutes = [x for x in lines if x["type"] == "minute"]
        if e.a.sleep_log:
            seen = {x["sleep"]["candidateMinutes"]: x["sleep"] for x in minutes if x.get("sleep")}
            for i in range(15):
                m = seen[300 + i]
                assert m["valid"] and m["tracked"] and not m["asleep"] and m["end"] == "none", m
                assert m["epochs"] == 12 and m["angleChanges"] == [i] + 11 * [0], m
        want = [
            sum(1 for x in minutes if x["steps"]), sum(x["steps"] for x in minutes),
            sum(1 for x in minutes if x["heartRate"]), sum(x["heartRate"] for x in minutes),
        ]
        db = "/data/system_ce/0/healthconnect/healthconnect.db"
        q = "; ".join((
            "SELECT count(*), sum(count) FROM steps_record_table",
            "SELECT count(*), sum(beats_per_minute) FROM heart_rate_record_series_table",
            "SELECT count(*) FROM sleep_session_record_table", "SELECT count(*) FROM sleep_stages_table",
        ))

        def rows():
            return [int(x) for x in re.split(r"[|\s]+", e.shell(f"sqlite3 -cmd \".timeout 20000\" {db} '{q}'"))]

        # Twice: the same records again must not become duplicates.
        for _ in range(2):
            e.ctl("health-connect", "resend")
            got = rows()
            # A real minute may have been added since the export.
            assert got[:4] == want or got[0] - want[0] in (0, 1) and got[2] - want[2] in (0, 1), (got, want)
            assert got[4] >= 1 and got[5] >= 2, got
        return f"{got[1]} steps in {got[0]} rows, {got[2]} heart rates, {got[4]} sleep session, {got[5]} stages; the export has {want}"

    def workout():
        """A real one on the watch with a pause; needs WATCH_IMAGES of our firmware. Then another end by hand."""
        def nap(seconds):
            """A reading every other second, as from the sensor during a workout."""
            for i in range(seconds):
                if i % 2 == 0:
                    e.watch("heart-rate", "150")
                time.sleep(1)

        def sessions_all():
            path = e.ctl("health", str(e.dir / "workout.jsonl"), "--start", "1h")["file"]
            return [x for x in map(json.loads, open(path)) if x["type"] == "session" and x["kind"] == "OpenWorkout"]

        def sessions():
            return [x for x in sessions_all() if x["pauses"]]

        db = "/data/system_ce/0/healthconnect/healthconnect.db"

        def sql(q):
            return e.shell(f"sqlite3 -cmd \".timeout 20000\" {db} '{q}'").split()

        def in_health_connect(w):
            rows = [x.split("|") for x in sql("SELECT row_id, start_time, end_time FROM exercise_session_record_table")]
            mine = [r for r in rows if int(r[1]) == w["time"] * 1000]
            assert len(mine) == 1, (rows, w)
            row, start, end = mine[0]
            assert int(end) == (w["time"] + w["seconds"]) * 1000, (mine, w)
            parts = [tuple(map(int, x.split("|"))) for x in sql(
                f"SELECT segment_start_time, segment_end_time, segment_type FROM exercise_segments_table WHERE parent_key = {row} ORDER BY segment_start_time")]
            # In one piece from start to end
            assert parts[0][0] == int(start) and parts[-1][1] == int(end), (parts, w)
            assert all(a[1] == b[0] for a, b in zip(parts, parts[1:])), parts
            kinds = [p[2] for p in parts]
            pauses = [p for p in parts if p[2] == kinds[1]]
            assert kinds[0] != kinds[1] and [(p[0] // 1000, p[1] // 1000) for p in pauses] == [(p["start"], p["end"]) for p in w["pauses"]], (parts, w)
            return len(parts)

        def calories(w):
            """Active and total kilocalories in Health Connect: one record of each for every part without a pause."""
            edges = [w["time"], *(t for p in w["pauses"] for t in (p["start"], p["end"])), w["time"] + w["seconds"]]
            parts = [(a, b) for a, b in zip(edges[::2], edges[1::2]) if a < b]
            sums = []
            for kind, want in (("active", w["activeKiloCalories"]), ("total", w["activeKiloCalories"] + w["restingKiloCalories"])):
                rows = [x.split("|") for x in sql(f"SELECT start_time / 1000, end_time / 1000, energy FROM {kind}_calories_burned_record_table ORDER BY start_time")]
                assert [(int(a), int(b)) for a, b, _ in rows] == parts, (kind, rows, w)
                got = sum(float(x[2]) for x in rows) / 1000
                assert abs(got - want) < 0.01, (kind, got, want)
                sums.append(got)
            return sums

        def none_there():
            return sql("SELECT count(*) FROM active_calories_burned_record_table; SELECT count(*) FROM total_calories_burned_record_table") == ["0", "0"]

        e.watch("heart-rate", "150")
        # The Workout app: two tips on its first start, then the choice, one up from Run
        e.ctl("protocol", "0011003401fef82c8271764e2288de35a3fc18d43f")
        nap(5)

        def picture():
            e.watch("screenshot", str(e.dir / "workout.png"))
            return (e.dir / "workout.png").read_bytes()

        for button in ("select", "select", "up", "select"):
            before = picture()

            def pressed():
                """The watch drops a press while it changes the screen."""
                e.watch("button", button)
                for _ in range(5):
                    nap(1)
                    if picture() != before:
                        return True

            until(f"another screen after {button}", 40, pressed)
            nap(1)

        def logged(text):
            return (e.dir / "watch/console.log").read_text(errors="replace").count(text)

        def toggle():
            """The watch drops a press while it changes the screen, so the log has to show the pause."""
            before = logged("Paused a workout")

            def pressed_twice():
                e.watch("button", "select", "--times", "2")
                # On a busy host the line comes late, and a second try would undo the first
                for _ in range(10):
                    nap(1)
                    if logged("Paused a workout") > before:
                        return True

            until("pause or resume", 60, pressed_twice)

        until("the workout running", 30, lambda: logged("Starting a workout"))
        for seconds in (35, 15, 35):
            nap(seconds)
            toggle()

        def finished():
            for button in ("down", "select"):
                e.watch("button", button)
                nap(2)
            return logged("Stopping a workout")

        until("the workout ended", 30, finished)
        w = until("the workout on the phone", 180, sessions)[-1]
        paused = sum(p["end"] - p["start"] for p in w["pauses"])
        assert len(w["pauses"]) == 1 and 14 <= paused <= 60 and 80 <= w["seconds"] <= 180, w
        parts = until("the workout in Health Connect", 60, lambda: in_health_connect(w))

        # What the watch counted: 150 beats a minute are 8.4 kcal a minute for the body data of health(), gender Female (the default)
        moved = w["seconds"] - paused
        assert 0.7 * 8.4 <= w["activeKiloCalories"] / (moved / 60) <= 1.2 * 8.4 and w["restingKiloCalories"] >= 1, w
        assert not w["caloriesEstimated"], w
        # Without the permission the rest still works, and the status says what is missing
        assert none_there() and not e.ctl("health-connect")["calories"]["permission"]
        assert any("calories" in x for x in e.ctl("status")["phone"]["missing"])
        for g in GRANTS:
            if "CALORIES" in g:
                e.shell(g)
        e.ctl("health-connect", "on")
        watch_says = until("the calories in Health Connect", 60, lambda: calories(w))
        e.ctl("health-connect", "resend")
        until("the same after a resend", 60, lambda: calories(w))
        assert not e.ctl("status")["phone"]["missing"]

        end = w["time"] + w["seconds"]
        change = ["workout-correct", str(w["time"] + 20), "--end", str(end - 5),
                  "--pause", str(w["time"] + 10), str(w["time"] + 15), "--pause", str(w["time"] + 30), str(w["time"] + 40)]
        shown = e.ctl(*change)
        assert not shown["applied"] and shown["before"]["end"] == end and shown["after"]["end"] == end - 5, shown
        assert sessions()[-1] == w, "shown only, but changed"
        assert "outside the workout" in e.ctl(*change[:3], str(end - 5), "--pause", str(end - 9), str(end), fail=True)
        assert e.ctl(*change, "--apply")["healthConnect"]
        new = sessions()[-1]
        assert new["seconds"] == w["seconds"] - 5 and len(new["pauses"]) == 2 and new["steps"] == w["steps"], new
        in_health_connect(new)
        calories(new)
        # The resend writes the same record, no second one
        e.ctl("health-connect", "resend")
        in_health_connect(new)
        calories(new)

        # Its calories from the heart rate per minute: end and pauses stay
        shown = e.ctl(*change[:2], "--estimate-calories")
        assert not shown["applied"] and shown["after"]["caloriesEstimated"] and shown["estimatedFrom"]["withHeartRate"] >= 1, shown
        assert shown["after"]["pauses"] == new["pauses"] and shown["after"]["end"] == shown["before"]["end"], shown
        assert sessions()[-1] == new, "shown only, but changed"
        e.ctl(*change[:2], "--estimate-calories", "--apply")
        guess = sessions()[-1]
        assert guess["caloriesEstimated"] and guess["activeKiloCalories"] == shown["after"]["activeKiloCalories"] > 0, guess
        in_health_connect(guess)
        calories(guess)
        assert "estimated" in " ".join(sql("SELECT notes FROM exercise_session_record_table WHERE notes IS NOT NULL"))
        # The watch's own number, and one part instead of three: the others have to go
        e.ctl(*change[:2], "--active-kcal", "33", "--end", str(end - 5), "--apply")
        last = sessions_all()[-1]
        assert last["activeKiloCalories"] == 33 and not last["caloriesEstimated"] and not last["pauses"], last
        calories(last)
        assert sql("SELECT count(*) FROM exercise_session_record_table WHERE notes IS NOT NULL") == ["0"]
        e.ctl("health-connect", "resend")
        calories(last)
        return f"{w['seconds']} s with {paused} s of pause, {parts} segments, active and total kcal {watch_says}; corrected to {new['seconds']} s"

    def pulse(stop):
        """Light as the sensor sees it, 100 samples a second: beats 900 and 940 ms apart in turn, so RMSSD is 40 ms.
        Every 32nd beat is missing."""
        shape = lambda t: math.exp(-(t**2) / 128) + 0.45 * math.exp(-((t - 26) ** 2) / 288) if -40 < t < 90 else 0
        due, n, beat, times = time.monotonic(), 0, 0, [100.0]
        while not stop.is_set():
            while times[-1] < n + 300:
                beat += 1
                times.append(times[-1] + (90 if beat % 2 else 94) + (0 if beat % 32 else 92))
            times = [t for t in times if t > n - 100]
            # Two channels, the second one weaker. At once more than data logging can take in one piece.
            volume = [sum(shape(k - t) for t in times) + 0.5 * math.sin(k / 60) for k in range(n, n + 200)]
            values = [round(level - depth * v) for v in volume for level, depth in ((4_000_000, 40_000), (2_500_000, 20_000))]
            payload = struct.pack(">BBHI400i", 0, 2, 0, 0x01020304, *values)
            with socket.create_connection(("127.0.0.1", WATCH_PORT), timeout=5) as s:
                s.sendall(struct.pack(">HHH", 0xFEED, 200, len(payload)) + payload + b"\xbe\xef")
                time.sleep(0.05)
            n += 200
            due += 2
            stop.wait(max(0, due - time.monotonic()))

    def hrv():
        """Needs WATCH_IMAGES of our firmware with the beat log."""
        assert e.ctl("hrv", "schedule")["mode"] == "off"
        assert e.ctl("hrv", "show")["measurements"] == []
        stop = threading.Event()
        with concurrent.futures.ThreadPoolExecutor(1) as pool:
            sender = pool.submit(pulse, stop)
            try:
                return spot_and_night()
            finally:
                stop.set()
                sender.result()
                e.ctl("hrv", "rules", *(f"{x}=default" for x in ("windowSeconds", "minCoveredSeconds", "minNightWindows")))
                e.ctl("hrv", "schedule", "off")

    def spot_and_night():
        spot = e.ctl("hrv", "measure", "5", "--wait", timeout=700)
        assert spot["ended"] == "complete" and spot["lostRecords"] == 0, spot
        assert [w["valid"] for w in spot["windows"]] == [True] and abs(spot["windows"][0]["rmssd"] - 40) < 1, spot
        assert spot["windows"][0]["rejected"] >= 3 and 240 < spot["windows"][0]["coveredSeconds"] <= 301, spot
        assert spot["rawSeconds"] == 0, spot

        # The same with every sample
        spot = e.ctl("hrv", "measure", "1", "--raw", "--wait", timeout=700)
        assert spot["ended"] == "complete" and spot["rawComplete"] and 78 <= spot["rawSeconds"] <= 86, spot
        path = e.ctl("hrv", "export", str(e.dir / "ppg.jsonl"), "--raw")["file"]
        ppg = [json.loads(x) for x in open(path)]
        assert [x["seq"] for x in ppg] == list(range(len(ppg))), "records missing"
        assert all(b["number"] == a["number"] + len(a["samples"][0]) for a, b in zip(ppg, ppg[1:])), "samples missing"
        assert {tuple(x["settings"]) for x in ppg} == {(0x01020304, 0x01020304)}, ppg[0]
        light = [sum((x["samples"][c] for x in ppg), []) for c in (0, 1)]
        assert 3_900_000 < min(light[0]) < max(light[0]) < 4_050_000 and 2_400_000 < min(light[1]) < max(light[1]) < 2_550_000

        # A refusal comes at once
        e.watch("battery", "80", "--charging")
        until("tracking stopped by the charger", 30, lambda: "activity tracking stopped" in (e.dir / "watch/console.log").read_text(errors="replace"))
        begin = time.monotonic()
        refused = e.ctl("hrv", "measure", "1", "--raw", "--wait", timeout=700)
        assert refused["ended"] == "battery or charger" and not refused["rawComplete"] and time.monotonic() - begin < 60, refused
        e.watch("battery", "80")

        # A night in short: windows of a minute, two are enough
        e.ctl("hrv", "rules", "windowSeconds=60", "minCoveredSeconds=40", "minNightWindows=2")
        e.ctl("hrv", "schedule", "windows", "--start", "00:00", "--end", "00:00", "--window", "3", "--every", "30")
        console = e.dir / "watch/console.log"
        ended = lambda: console.read_text(errors="replace").count("HRV window ended: 1,")
        before = ended()
        until("scheduled window", 90, lambda: "HRV window: 3 min\n" in console.read_text(errors="replace").replace("\r", ""))
        # Without the phone: the watch keeps the records
        e.ctl("disconnect")
        until("window over", 260, lambda: ended() > before)
        e.ctl("connect")

        def arrived():
            ms = [m for m in e.ctl("hrv", "show")["measurements"] if not m["requested"]]
            return ms if ms and ms[-1]["ended"] == "complete" else None

        night = until("scheduled window on the phone", 60, arrived)[-1]
        assert night["lostRecords"] == 0 and sum(w["valid"] for w in night["windows"]) >= 2, night
        path = e.ctl("hrv", "export", str(e.dir / "hrv.jsonl"))["file"]
        raw = [json.loads(x) for x in open(path)]
        beats = [[t, g] for x in raw if not x["requested"] for t, g in zip(x["timeMs"], x["gap"])]
        rr = [b[0] - a[0] for a, b in zip(beats, beats[1:]) if b[1] == 0][12:]
        assert rr and all(min(abs(r - x) for x in (900, 940, 1820, 1860)) < 4 for r in rr), rr

        db = "/data/system_ce/0/healthconnect/healthconnect.db"
        rows = lambda: e.shell(f"sqlite3 -cmd \".timeout 20000\" {db} 'SELECT heart_rate_variability_millis FROM heart_rate_variability_rmssd_record_table'").split()
        assert rows() == [], "written before the night was over"
        # The next day: one record, and still one after writing it again
        now = int(e.shell("date +%s"))
        e.shell("settings put global auto_time 0")
        try:
            e.shell(f"date @{now + 86400}")
            nights = e.ctl("hrv", "show", "--start", "3d")["nights"]
            assert len(nights) == 1 and abs(nights[0]["rmssd"] - 40) < 1, nights
            assert abs(nights[0]["inHealthConnect"] - nights[0]["rmssd"]) < 0.1, nights
            e.ctl("health-connect", "resend")
            assert len(rows()) == 1 and abs(float(rows()[0]) - nights[0]["rmssd"]) < 0.1, rows()
        finally:
            e.shell(f"date @{int(time.time())}; settings put global auto_time 1")
        return f"RMSSD {rows()[0]} ms in Health Connect, {len(beats)} beats in the night, {len(light[0])} samples captured"

    def voice():
        """Conversations between a simulated watch and a fake Sophon (./voice.py), through the real app."""
        import voice as v
        return v.run(e, until, SDK, EMU_PORT, WATCH_PORT, commands)

    def declare(name="watch.json", **changes):
        """Two faces, one with settings of its own (TimeStyle: colours it takes by app message)."""
        doc = {
            "apps": {
                "sliding-text": {"pbw": E["TEST_PBW"]},
                "timestyle": {"pbw": E["SETTINGS_PBW"], "network": False, "settings": {"SettingColorBG": 0xFF0000, "SettingColorSidebar": 0x0000FF}},
            },
            "face": "timestyle",
            "settings": {"clock24h": True, "lightTimeoutMs": 4200, "vibeIntensity": "low", "qlUp": "sliding-text"},
            "health": {"hrmEnabled": True, "trackingEnabled": True},
            "healthConnect": True,
            "phone": {"watch": {"watchConfig": {"calendarPins": False}}},
            **changes,
        }
        (e.dir / name).write_text(json.dumps(doc))
        return str(e.dir / name)

    def timestyle_uuid():
        return next(a["uuid"] for a in e.ctl("apps") if a["name"] == "TimeStyle")

    def colours_shown(dismiss):
        """The declared red and blue cover most of the watch's own frame buffer."""
        from PIL import Image

        def shot():
            if dismiss:
                e.ctl("press", "back")
            path = e.dir / "colours.png"
            e.ctl("screenshot", str(path))
            with Image.open(path) as im:
                seen = {c: n for n, c in im.convert("RGB").getcolors(1 << 20)}
            return seen.get((255, 0, 0), 0) > 15000 and seen.get((0, 0, 255), 0) > 3000

        until("the declared colours on the watch", 60, shot)

    def in_place(dismiss=False):
        s = e.connected()
        assert s["watches"][0]["runningApp"] == s["activeFace"]["uuid"] == timestyle_uuid(), s
        colours_shown(dismiss)

    def declared_apply():
        package = next(a["package"] for a in e.ctl("notification-apps") if a["mute"] == "always")
        (e.dir / "private.json").write_text(json.dumps({"health": {"heightMm": 1812}, "notifications": {package: "weekends"}}))
        e.ctl("private", str(e.dir / "private.json"))
        file = declare()
        planned = e.declared("plan", file, code=4)
        assert planned == {k: "change" for k in planned} and "face" in planned, planned
        assert e.declared("apply", file) == planned
        assert e.ctl("health-settings")["heightMm"] == 1812
        assert next(a for a in e.ctl("notification-apps") if a["package"] == package)["mute"] == "weekends"
        in_place()
        return f"{len(planned)} items"

    def declared_again():
        file = str(e.dir / "watch.json")
        before = e.ctl("status")["watches"][0]
        assert e.declared("apply", file) == {} == e.declared("plan", file)
        assert e.ctl("status")["watches"][0]["runningApp"] == before["runningApp"]

    def declared_drift():
        file = str(e.dir / "watch.json")
        # On the watch itself, not through the phone: the hardware port sets the time format.
        e.watch("time-format", "12")
        until("the phone knows", 60, lambda: next(r for r in e.ctl("settings") if r["id"] == "clock24h")["value"] == "false")
        e.ctl("face", "Tictoc")
        assert e.declared("apply", file, code=3) == {"settings.clock24h": "by hand", "face": "by hand"}
        assert next(r for r in e.ctl("settings") if r["id"] == "clock24h")["value"] == "false"
        assert e.declared("apply", file, "--overwrite", "face", code=3) == {"settings.clock24h": "by hand", "face": "change"}
        in_place()

    def declared_restart():
        """A reboot of the watch is no reset."""
        out = until("the connection settled", 120, lambda: (r := e.declared("reapply")) != {"skipped": "just connected"} and r)
        assert "same connection" in out.get("skipped", ""), f"apply is a look too: {out}"
        e.watch_restart(fresh=False)
        out = until("a look after the reboot", 180, lambda: (r := e.declared("reapply")) and "skipped" not in r and r)
        assert out == {"reset": False, "byHand": 1}, out

    def declared_reset():
        e.watch_restart(fresh=True)
        assert e.connected()["watches"][0]["runningApp"] != timestyle_uuid(), "the reset left the face"
        out = until("the reset noticed", 180, lambda: (r := e.declared("reapply")) and "skipped" not in r and r)
        assert out["reset"] and not out["failed"], out
        # The notification that tells about it covers the face; a press while it opens is dropped.
        in_place(dismiss=True)
        settings = {r["id"]: r["value"] for r in e.ctl("settings")}
        assert (settings["lightTimeoutMs"], settings["vibeIntensity"]) == ("4200", "Low"), settings
        assert settings["clock24h"] == "false", "the change made by hand before the reset is gone"
        assert "skipped" in e.declared("reapply")
        assert e.declared("plan", str(e.dir / "watch.json"), code=3) == {"settings.clock24h": "by hand"}
        return f"restored {out['restored']}"

    def declared_errors():
        file = declare("bad.json", settings={"clock24h": True, "lightTimeoutMs": 99999, "vibeIntensity": "High"})
        out = e.declared("apply", file, code=1)
        assert out["settings.lightTimeoutMs"] == "error" and out["settings.vibeIntensity"] == "change", out
        assert "body data" in e.ctl("plan", declare("private-in-public.json", health={"weightDag": 7000}), fail=True)

    def pressed():
        """Injected buttons and touch: the running app and the picture change, and Back returns."""
        def picture(name):
            e.ctl("screenshot", str(e.dir / f"{name}.png"))
            return (e.dir / f"{name}.png").read_bytes()

        def app():
            return e.connected()["watches"][0]["runningApp"]

        face = app()
        out = e.ctl("press", "select")
        assert out["confirmed"] or "unknown" in out["note"], out
        until("an app instead of the face", 20, lambda: app() != face)
        launcher, first = app(), picture("press-select")
        e.ctl("press", "down")
        assert picture("press-down") != first, "Down changed nothing"
        e.ctl("swipe", "right")
        until("the face after a swipe", 20, lambda: app() == face)
        e.ctl("press", "select")
        until("the launcher", 20, lambda: app() == launcher)
        e.ctl("touch", "100", "114")
        until("the touched app", 20, lambda: app() not in (face, launcher))
        # One at a time: the watch drops a press while it changes the screen.
        e.ctl("press", "back")
        until("the launcher again", 20, lambda: app() == launcher)
        e.ctl("press", "back")
        until("the face again", 20, lambda: app() == face)
        return "confirmed by the watch" if out["confirmed"] else "seen on the watch, its answer is not passed on"

    def declared_remove():
        doc = json.loads((e.dir / "watch.json").read_text())
        del doc["apps"]["sliding-text"], doc["settings"]
        (e.dir / "less.json").write_text(json.dumps(doc))
        e.declared("apply", str(e.dir / "less.json"))
        assert any(a["name"] == "Sliding Text" for a in e.ctl("apps"))
        e.declared("apply", str(e.dir / "less.json"), "--remove-undeclared")
        names = [a["name"] for a in e.ctl("apps")]
        assert "Sliding Text" not in names and "Tictoc" in names, names
        in_place()

    def soak():
        e.shell("dumpsys battery unplug; input keyevent KEYCODE_SLEEP; dumpsys deviceidle force-idle deep")
        for _ in range(e.a.soak * 60):
            time.sleep(1)
        assert e.shell("dumpsys deviceidle get deep") == "IDLE"
        t = time.monotonic()
        s = e.connected()
        assert s and s["phone"]["dozing"], s
        seconds = time.monotonic() - t
        drops = (e.dir / "linkd.log").read_text().count("no answer to a ping")
        e.shell("dumpsys deviceidle unforce; dumpsys battery reset; input keyevent KEYCODE_WAKEUP")
        return f"answered in {seconds:.1f} s after {e.a.soak} min of doze, {drops} dropped links"

    step("server up, strangers refused before enrolment", lambda: (e.tls(), e.linkd_start(), e.nginx_start(), None)[-1])
    if not e.a.reconnect:
        e.watch_start()
    step("phone boots", e.phone_start)
    # Right after the boot adbd may still drop connections.
    until("adb root", 60, lambda: (e.adb("root"), e.shell("id -u"))[1] == "0")
    step("app installed, permissions by adb", install)
    step("key approved", approve)
    step("strangers refused", strangers)
    if e.a.reconnect:
        step("app in background", e.background)
        step("back after the server was away", reconnect)
        print(f"{len(results)} steps passed")
        return
    step("watch connected", pair)
    step("app in background", e.background)
    step("health tracking on, Health Connect on", health)
    if e.a.voice_firmware:
        import voice as v
        step("voice conversations, firmware included", lambda: v.run_firmware(e, until, WATCH_PORT))
        step("commands after them", lambda: commands("voice"))
        print(f"{len(results)} steps passed")
        return
    step("steps, heart rate and sleep reach Health Connect", health_connect)
    if e.a.sleep_log:
        print(f"{len(results)} steps passed")
        return
    if e.a.workout:
        step("a workout with a pause reaches Health Connect", workout)
        print(f"{len(results)} steps passed")
        return
    if e.a.hrv:
        step("heart beats become one value in Health Connect", hrv)
        print(f"{len(results)} steps passed")
        return
    if e.a.voice:
        step("voice conversations", voice)
        print(f"{len(results)} steps passed")
        return
    step("declared: applied", declared_apply)
    step("declared: nothing left to apply", declared_again)
    step("declared: changes by hand are kept", declared_drift)
    step("declared: a reboot is no reset", declared_restart)
    step("declared: back after a reset", declared_reset)
    step("declared: one bad item", declared_errors)
    step("declared: undeclared apps removed on request", declared_remove)
    step("buttons and touch", pressed)
    if e.a.declared:
        print(f"{len(results)} steps passed")
        return
    step("commands in background", lambda: commands("background"))
    step("settings", settings)
    step("refusals", refusals)
    step("firmware transfer", flash)
    step("logs", lambda: (e.ctl("logs", str(e.dir / "watch.log"))["file"], f"{(e.dir / 'watch.log').stat().st_size} bytes")[1])
    step("notification", lambda: (e.ctl("notify", "Hello", "from the server"), e.same_picture("notification"))[1])
    step("app process killed", killed)
    step("phone rebooted, app never opened", reboot)
    step("doze", doze)
    step("network lost and back", network)
    step("server restarted", servers)
    step("no app of another host", another_host)
    step("app updates itself without a tap", update)
    if e.a.soak:
        step("long doze", soak)
    print(f"{len(results)} steps passed")


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--apk", required=True, help="unsigned, unstamped release APK")
    p.add_argument("--state", required=True)
    p.add_argument("--soak", type=int, default=0, metavar="MINUTES", help="also leave the phone dozing that long")
    p.add_argument("--declared", action="store_true", help="stop after the steps of the declared watch")
    p.add_argument("--workout", action="store_true", help="a workout with a pause instead of the later steps; our firmware")
    p.add_argument("--hrv", action="store_true", help="heart rate variability instead of the later steps; 15 minutes, our firmware")
    p.add_argument("--sleep-log", action="store_true", help="check the sleep fields of the minutes instead of the later steps; our firmware")
    p.add_argument("--voice", action="store_true", help="conversations with a fake assistant instead of the later steps")
    p.add_argument("--voice-firmware", action="store_true", help="the same with images that have services/talk (TALK, VOICE_WAVS)")
    p.add_argument("--reconnect", action="store_true", help="only how fast the phone is back after the server was away; 40 minutes, no watch")
    p.add_argument("--keep", action="store_true", help="leave everything running until killed")
    a = p.parse_args()
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    e = Env(a)
    try:
        test(e)
        code = 0
    except Exception as err:
        print(f"FAILED: {err!r}"[:3000], flush=True)
        import traceback
        traceback.print_exc()
        code = 1
        try:
            (e.dir / "logcat.txt").write_text(e.adb("logcat", "-d", timeout=60))
        except Exception:
            pass
    if a.keep:
        print("kept running", flush=True)
        signal.pause()
    e.close()
    sys.exit(code)


if __name__ == "__main__":
    main()
