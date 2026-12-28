"""End-to-end test of adb after a restart: the release APK on an emulated Android 17 phone, our daemon
and adb_recover.py. Same environment as run.py, plus ADB_RECOVER; no watch needed.

The image is changed to behave like a phone: port 5555 closed after a boot, keys checked, a PIN set.
Different from a real phone: the server cannot dial the emulated Wi-Fi, so `relay` stands where
systemd's socket is and swaps the reported address for a port forward of the emulator.
"""

import json
import re
import signal
import socketserver
import subprocess
import sys
import threading
import time
import traceback
from pathlib import Path

import run
from run import E, PKG, SDK, sh, until

run.IMAGE = Path("system-images/android-37.0/google_apis/x86_64")
run.ADB_PORT = 15067
PIN = "2580"


class Env(run.Env):
    def spawn(self, name, *cmd):
        if name == "phone":
            cmd = (*cmd, "-writable-system")
        if name == "linkd":
            cmd = (*cmd, "--adb-socket", self.dir / "adb.sock")
        return super().spawn(name, *cmd)

    def root(self):
        self.adb("root", check=False)
        until("adb root", 60, lambda: self.shell("id -u", timeout=10) == "0")
        # Boots with this set, so that 5555 is closed (the image opens it otherwise). Read when adbd
        # starts: cleared now, it does not get in the way of `tcpip`, and no phone has it.
        self.shell("setprop service.adb.listen_addrs ''")

    def keep_closed(self, on):
        """While logins are refused: adbd may abort then, and without USB, as here, it starts again with 5555 open.
        With USB (/dev/usb-ffs/adb/ep0) it does not, see read_listen_addrs in adbd's main.cpp."""
        self.shell(f"setprop service.adb.listen_addrs '{'vsock:5555' if on else ''}'")

    def reboot(self):
        before = self.shell("cat /proc/sys/kernel/random/boot_id")
        self.adb("reboot")
        until("reboot", 180, lambda: self.shell("cat /proc/sys/kernel/random/boot_id", timeout=10) not in ("", before))
        self.booted()

    def forward(self, port):
        self.adb("emu", "redir", "add", f"tcp:{port}:{port}", check=False)

    def recover(self, line):
        r = subprocess.run(
            [sys.executable, E["ADB_RECOVER"], "--adb", SDK / "platform-tools/adb", "--key", self.dir / "adbkey", "--network", "127.0.0.0/8"],
            input=line, capture_output=True, text=True, timeout=120,
        )
        with open(self.dir / "recover.log", "a") as f:
            f.write(r.stderr)
        return json.loads(r.stdout)

    def relay(self):
        env = self
        self.reports = []
        self.lie = self.hold = False

        class Handler(socketserver.StreamRequestHandler):
            def handle(self):
                report = json.loads(self.rfile.readline())
                env.reports.append(report)
                while env.hold:
                    time.sleep(0.2)
                env.forward(report["port"])
                env.forward(5555)
                if env.lie:
                    # While the right number is there to be read.
                    assert f"adb nonce: {report['nonce']}" in env.shell(f"dumpsys activity service {run.SERVICE}")
                    report["nonce"] = "0" * 32
                answer = env.recover(json.dumps({**report, "addresses": ["127.0.0.1"]}) + "\n")
                self.wfile.write(json.dumps(answer).encode() + b"\n")

        server = socketserver.ThreadingUnixStreamServer(str(self.dir / "adb.sock"), Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()

    # --- what the phone shows

    def setting(self, name):
        return self.shell(f"settings get global {name}")

    def open5555(self):
        return ":5555 " in self.shell("ss -ltn")

    def tls_port(self):
        return int(re.search(r"tls_port=(\d+)", self.shell("dumpsys adb"))[1])

    def recovery(self, *args):
        return self.ctl("adb-recovery", *args)

    def app(self, name):
        """One value of the app's state; None while the link is down, which `until` waits out."""
        phone = self.recovery()["phone"]
        return None if phone == "not connected" else phone[name]

    def deaf(self, on):
        """No mDNS reaches the phone, not even its own. On a Pixel the app's search found nothing either, for a reason unknown."""
        for tables in ("iptables", "ip6tables"):
            self.shell(f"{tables} -w {'-I' if on else '-D'} INPUT -p udp --dport 5353 -j DROP")

    def attempts(self):
        return len(self.reports)

    def tap(self, resource):
        def bounds():
            self.shell("uiautomator dump /sdcard/u.xml")
            return re.search(rf'resource-id="{resource}"[^>]*bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"', self.shell("cat /sdcard/u.xml"))

        x1, y1, x2, y2 = map(int, until(f"{resource} on the screen", 60, bounds).groups())
        self.shell(f"input tap {(x1 + x2) // 2} {(y1 + y2) // 2}")

    def unlock(self):
        """Again if need be: right after the boot a busy phone's lock screen loses what is typed."""
        for left in reversed(range(4)):
            self.shell("input keyevent KEYCODE_WAKEUP; wm dismiss-keyguard")
            time.sleep(1)
            self.shell(f"input text {PIN}; input keyevent KEYCODE_ENTER")
            try:
                return until("unlocked storage", 20 if left else 60, lambda: "RUNNING_UNLOCKED" in self.shell("dumpsys activity users"))
            except RuntimeError:
                if not left:
                    raise


def test(e):
    count = 0

    def step(name, fn):
        nonlocal count
        t = time.monotonic()
        value = fn()
        count += 1
        print(f"ok   {name} ({time.monotonic() - t:.1f} s){'' if value is None else f': {value}'}", flush=True)

    def phone():
        e.phone_start()
        e.root()
        e.adb("remount", check=False)
        e.reboot()
        e.root()
        e.adb("remount")
        for pub in e.dir.glob("*/adbkey.pub"):  # the harness itself must stay in
            e.shell(f"echo '{pub.read_text().strip()}' >> /data/misc/adb/adb_keys")
        e.shell("sed -i s/ro.adb.secure=0/ro.adb.secure=1/ /system_ext/etc/build.prop")
        e.shell("echo service.adb.listen_addrs=vsock:5555 > /data/local.prop; chmod 600 /data/local.prop")
        e.reboot()
        e.root()
        assert e.shell("getprop ro.adb.secure") == "1" and not e.open5555()

    def install():
        sh(SDK / "platform-tools/adb", "keygen", e.dir / "adbkey", env=e.env)
        e.adb("install", "-r", e.apk(), timeout=600)
        for g in run.GRANTS:
            e.shell(g, check=False)
        e.shell(f"monkey -p {PKG} -c android.intent.category.LAUNCHER 1")
        text = until("link service", 60, lambda: (t := e.shell(f"dumpsys activity service {run.SERVICE}")) and "key: " in t and t)
        key = re.search(r"key: ([0-9a-f]{64})", text)[1]
        until("pending key", 60, lambda: key in e.ctl("devices")["pending"])
        e.ctl("approve", key)
        until("connected", 60, lambda: e.ctl("devices")["connected"])
        e.background()

    def off_by_default():
        s = e.recovery()
        assert not s["phone"]["enabled"] and s["server"] is None, s
        assert e.setting("adb_wifi_enabled") == "0" and not e.reports

    def no_permission():
        s = e.recovery("now")["phone"]
        assert not s["permission"] and "lacks WRITE_SECURE_SETTINGS" in s["last"], s
        assert e.setting("adb_wifi_enabled") == "0" and not e.reports
        e.shell(f"pm grant {PKG} android.permission.WRITE_SECURE_SETTINGS")
        return s["last"]

    def no_developer_options():
        e.shell("settings put global development_settings_enabled 0")
        s = e.recovery("now")["phone"]
        assert "developer options are off" in s["last"], s
        assert e.setting("adb_wifi_enabled") == "0" and not e.reports
        e.shell("settings put global development_settings_enabled 1")

    def asks():
        """A Wi-Fi network Android has not been told about, and a server whose key it does not know."""
        e.keep_closed(True)
        t = time.monotonic()
        early = e.recovery("now")
        seconds = time.monotonic() - t
        assert "may be asking" in early["phone"]["last"] and early["server"] is None and seconds < 60, (seconds, early)
        # The answer is there, the attempt goes on.
        e.tap("android:id/alwaysUse")
        e.tap("android:id/button1")
        out = until("result of the server", 120, lambda: (r := e.recovery())["server"] and "server: " in r["phone"]["last"] and r)
        assert "does not know this server's adb key" in out["server"]["text"], out
        # Android 17's adbd now and then aborts on a refused login (a destroyed mutex) and is started again.
        until("adb back", 30, lambda: e.shell("echo up", timeout=10) == "up")
        assert not e.open5555() and e.setting("adb_wifi_enabled") == "0"
        # Not the old answer again, although the last attempt had been a slow one.
        again = e.recovery("now")
        assert "server: " in again["phone"]["last"] and again["phone"]["last"] != out["phone"]["last"], again
        until("adb back", 30, lambda: e.shell("echo up", timeout=10) == "up")
        e.keep_closed(False)
        return f"answer after {seconds:.0f} s: {early['phone']['last']}; then {out['phone']['last']}"

    def wrong_phone():
        """A report whose secret the phone at the other end does not show."""
        pub = (e.dir / "adbkey.pub").read_text().strip()
        # Read into Android's key store at boot, where a paired key is too; it rewrites the file from there.
        e.shell(f"echo '{pub}' >> /data/misc/adb/adb_keys")
        e.reboot()
        e.root()
        linked()
        e.lie = True
        r = e.recovery("now")["server"]
        e.lie = False
        assert "is not the phone that sent the report" in r["text"], r
        assert not e.open5555() and e.setting("adb_wifi_enabled") == "0"
        assert e.setting("adb_allowed_connection_time") == "null", "changed a phone that did not show the secret"
        return r["text"]

    def linked():
        """After a reboot the server may hold the old connection for a while."""
        until("this boot's app", 300, lambda: e.recovery()["phone"] != "not connected")

    def forgotten():
        """Android drops a key by itself; logins over TLS do not keep it. Said as such, and a recovery ends the expiry."""
        def known():
            return pub.split()[0] in e.shell("cat /data/misc/adb/adb_keys")

        pub = (e.dir / "adbkey.pub").read_text().strip()
        assert e.setting("adb_allowed_connection_time") == "0" and known()
        e.shell("settings put global adb_allowed_connection_time 1000")
        until("the key forgotten", 90, lambda: not known())
        e.shell("setprop service.adb.tcp.port 0; setprop service.adb.listen_addrs vsock:5555; setprop ctl.restart adbd", check=False)
        until("5555 closed", 60, lambda: e.shell("echo up", timeout=10) == "up" and not e.open5555())
        s = e.recovery("now")
        assert "does not know this server's adb key" in s["server"]["text"], s
        until("adb back", 30, lambda: e.shell("echo up", timeout=10) == "up")  # as in asks()
        assert not e.open5555()
        e.keep_closed(False)
        return s["server"]["text"]

    def paired():
        """By hand on the phone, with the command for root here; then the next recovery works again."""
        def screen():
            e.shell("uiautomator dump /sdcard/u.xml")
            return e.shell("cat /sdcard/u.xml")

        def tap(text):
            def there():
                if m := re.search(rf'text="{text}"[^>]*bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"', screen()):
                    return m
                e.shell("input swipe 360 900 360 500 500")

            x1, y1, x2, y2 = map(int, until(text, 120, there).groups())
            e.shell(f"input tap {(x1 + x2) // 2} {(y1 + y2) // 2}")

        def pair(code):
            return subprocess.run(
                [sys.executable, E["ADB_RECOVER"], "--adb", SDK / "platform-tools/adb", "--key", e.dir / "adbkey", "--network", "127.0.0.0/8", "--pair", f"127.0.0.1:{port}"],
                input=code + "\n", capture_output=True, text=True, timeout=120,
            )

        e.shell("settings put global adb_wifi_enabled 1; input keyevent KEYCODE_WAKEUP; wm dismiss-keyguard; am start -a android.settings.APPLICATION_DEVELOPMENT_SETTINGS")
        tap("Wireless debugging")
        tap("Pair device with pairing code")
        code = until("the code", 30, lambda: re.search(r'text="(\d{6})"', screen()))[1]
        port = re.search(r'text="[\d.]+:(\d+)"', screen())[1]
        e.forward(port)
        r = pair(code)
        assert r.returncode == 0 and code not in r.stdout + r.stderr, r
        assert pair(code).returncode, "the window is gone, the code still worked"
        e.shell("input keyevent KEYCODE_HOME; settings put global adb_wifi_enabled 0")
        until("wireless debugging off", 30, lambda: e.tls_port() == 0)
        s = e.recovery("now")
        assert s["server"]["ok"], s
        until("adb back", 30, lambda: e.shell("echo up", timeout=10) == "up")  # `tcpip` restarts adbd
        assert e.open5555() and e.setting("adb_allowed_connection_time") == "0", s
        return r.stdout.strip()

    def back(since, usb=True):
        until("port 5555 open", 240, e.open5555)
        seconds = time.monotonic() - since
        until("result on the phone", 60, lambda: "is open again" in (e.app("last") or ""))
        # `tcpip` restarted adbd, and with it our own way in.
        until("our own way in", 60, lambda: e.shell("echo up", timeout=10) == "up")
        if usb:
            until("wireless debugging off again", 30, lambda: e.setting("adb_wifi_enabled") == "0" and e.tls_port() == 0)
        else:
            assert "stays on because USB debugging is off" in e.app("last") and e.setting("adb_wifi_enabled") == "1"
        assert re.search(r"inet ([0-9.]+)", e.shell("ip -4 addr show wlan0"))[1] in e.reports[-1]["addresses"], e.reports[-1]
        s = e.recovery()
        assert s["server"]["ok"] and s["phone"]["port5555"] and s["phone"]["wirelessDebugging"] != usb, s
        assert e.setting("adb_allowed_connection_time") == "0", "the key would expire"
        # The dump line is gone with the attempt.
        assert "adb nonce" not in e.shell(f"dumpsys activity service {run.SERVICE}")
        return f"{seconds:.0f} s; phone: {s['phone']['last']}; server: {s['server']['text']}"

    def by_hand():
        linked()
        t = time.monotonic()
        s = e.recovery("now")
        assert "is open again" in s["phone"]["last"], s
        return back(t)

    def restart():
        """As on the real phone: a known Wi-Fi network, USB debugging off, so no adbd at all, and the phone's own
        announcement not heard."""
        e.recovery("on")
        e.shell(f"locksettings set-pin {PIN}")
        e.reboot()
        e.root()
        n = e.attempts()
        assert not e.open5555()
        for _ in range(20):
            time.sleep(1)
        assert not e.open5555() and e.attempts() == n and not e.shell(f"pidof {PKG}", check=False), "worked before the first unlock"
        e.deaf(True)
        # Our own way in ends with adbd, so the phone does this part alone, outside of adbd's process group.
        e.shell("rm -f /data/local/tmp/adbd")
        script = f"""echo $$ > /sys/fs/cgroup/cgroup.procs
settings put global adb_enabled 0
while [ "$(getprop init.svc.adbd)" != stopped ]; do sleep 1; done
echo stopped > /data/local/tmp/adbd
while ! dumpsys activity users | grep -q RUNNING_UNLOCKED; do
input keyevent KEYCODE_WAKEUP; wm dismiss-keyguard; sleep 1; input text {PIN}; input keyevent KEYCODE_ENTER; sleep 10
done"""
        (e.dir / "alone.sh").write_text(script)
        e.adb("push", e.dir / "alone.sh", "/data/local/tmp/alone.sh")
        t = time.monotonic()
        e.shell("setsid sh /data/local/tmp/alone.sh > /dev/null 2>&1 < /dev/null &", check=False)
        until("a report of the phone", 240, lambda: e.attempts() > n)

        def back_in():
            e.adb("reconnect", "offline", check=False)
            return e.shell("cat /data/local/tmp/adbd", timeout=10) == "stopped"

        until("our own way in", 120, back_in)
        result = back(t, usb=False)
        seen = e.app("seen")
        assert seen["port"] == e.reports[-1]["port"] and not seen["mdns"]["own"], seen
        assert e.attempts() == n + 1, e.reports[n:]
        assert PKG not in e.shell("dumpsys activity activities | grep ResumedActivity", check=False), "an activity was opened"
        # USB debugging on again: the next event switches Wireless debugging off.
        e.deaf(False)
        e.shell("settings put global adb_enabled 1")
        e.recovery("on")
        until("wireless debugging off", 60, lambda: e.setting("adb_wifi_enabled") == "0")
        assert e.open5555()
        return f"after the unlock {result}; seen: {json.dumps(seen)}"

    def quiet():
        """Port open: neither time nor a new Wi-Fi connection starts anything."""
        n = e.attempts()
        e.shell("svc wifi disable")
        time.sleep(1)
        e.shell("svc wifi enable")
        until("link back", 300, lambda: e.app("wifi"))
        for _ in range(60):
            time.sleep(1)
            assert e.setting("adb_wifi_enabled") == "0"
        assert e.attempts() == n and e.open5555()

    def later_wifi():
        """The restart happened away from Wi-Fi."""
        e.shell("svc wifi disable")
        until("Wi-Fi off", 30, lambda: "Wifi is disabled" in e.shell("cmd wifi status"))
        for _ in range(15):  # Android writes settings to disk with a delay
            time.sleep(1)
        e.reboot()
        e.root()
        assert "Wifi is disabled" in e.shell("cmd wifi status"), "the test's Wi-Fi is on"
        e.unlock()
        n = e.attempts()
        until("link over mobile data", 300, lambda: e.ctl("devices")["connected"])
        for _ in range(20):
            time.sleep(1)
        assert e.attempts() == n and not e.open5555() and e.setting("adb_wifi_enabled") == "0"
        e.shell("svc wifi enable")
        return "after Wi-Fi came back " + back(time.monotonic())

    def interrupted():
        """The app dies in the middle of an attempt: Wireless debugging does not stay on."""
        e.reboot()
        e.root()
        e.hold = True
        e.unlock()
        until("wireless debugging on", 240, lambda: e.setting("adb_wifi_enabled") == "1")
        e.shell(f"kill -9 $(pidof {PKG})")
        e.hold = False
        until("wireless debugging off", 240, lambda: e.setting("adb_wifi_enabled") == "0")

    def switched_off():
        e.recovery("off")
        e.reboot()
        e.root()
        e.unlock()
        n = e.attempts()
        until("link back", 300, lambda: e.app("wifi"))
        for _ in range(20):
            time.sleep(1)
        assert e.attempts() == n and not e.open5555() and e.setting("adb_wifi_enabled") == "0"

    step("server up", lambda: (e.tls(), e.relay(), e.linkd_start(), e.nginx_start(), None)[-1])
    step("phone boots, 5555 closed, keys checked", phone)
    step("app installed and approved", install)
    step("off by default", off_by_default)
    step("without the permission nothing happens", no_permission)
    step("developer options off: left alone", no_developer_options)
    step("new Wi-Fi network: Android asks; unknown server key refused", asks)
    step("another phone than the reporting one refused", wrong_phone)
    step("5555 opened on request", by_hand)
    step("restart: 5555 back by itself after the first unlock", restart)
    step("nothing happens while 5555 is open", quiet)
    step("restart without Wi-Fi, Wi-Fi later", later_wifi)
    step("app killed during an attempt", interrupted)
    step("switched off", switched_off)
    step("a forgotten key is named", forgotten)
    step("paired again, recovery works", paired)
    print(f"{count} steps passed", flush=True)


def main():
    class Args:
        apk, state = sys.argv[1:3]

    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    e = Env(Args)
    code = 1
    try:
        test(e)
        code = 0
    except Exception as err:
        print(f"FAILED: {err!r}"[:3000], flush=True)
        traceback.print_exc()
        try:
            (e.dir / "logcat.txt").write_text(e.adb("logcat", "-d", timeout=60, errors="replace"))
        except Exception as log:
            print("no logcat:", log, flush=True)
        if "--keep" in sys.argv:
            print("kept running", flush=True)
            signal.pause()
    finally:
        e.close()
    sys.exit(code)


if __name__ == "__main__":
    main()
