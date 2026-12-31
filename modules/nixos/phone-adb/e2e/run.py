"""End-to-end test: the release APK on an emulated Android 17 phone, our nginx rules and daemon, plain adb through
the tunnel. The rig (emulator, a phone that checks keys and starts with 5555 closed) is pebble-link's e2e/adb.py.

  env -i HOME=... PATH=<e2e tools> ANDROID_SDK=... python3 run.py APK STATE_DIR [--keep]

Not covered: GrapheneOS, a real Wi-Fi network and mobile data, a night of doze.
"""

import json
import os
import re
import signal
import subprocess
import sys
import time
import traceback
from pathlib import Path

HERE = Path(__file__).resolve().parent
# The shared rig; this file runs as __main__, so the name `run` is the rig's.
sys.path[0] = str(HERE.parent.parent / "pebble-link/e2e")
import run as rig  # noqa: E402
import adb as phone_rig  # noqa: E402

sh, until, SDK = rig.sh, rig.until, rig.SDK
PKG = "com.davhau.phoneadb"
SERVICE = f"{PKG}/.LinkService"
TLS_PORT = 18543
# The agent's adb, apart from the harness' own.
AGENT_ADB_PORT = 15077
ADB = SDK / "platform-tools/adb"


class Env(phone_rig.Env):
    def __init__(self, a):
        super().__init__(a)
        self.agent = {**self.env, "HOME": str(self.dir / "agent"), "ANDROID_USER_HOME": str(self.dir / "agent/.android"),
                      "ANDROID_ADB_SERVER_PORT": str(AGENT_ADB_PORT), "PHONE_ADB_CONTROL": str(self.dir / "one/control.sock"),
                      "PHONE_ADB_SOCKET": str(self.dir / "one/adb.sock"), "PATH": f"{SDK}/platform-tools:{os.environ['PATH']}"}
        (self.dir / "agent").mkdir(exist_ok=True)
        self.serial = f"localfilesystem:{self.dir}/one/adb.sock"

    # --- server

    def daemon(self, name):
        d = self.dir / name
        (d / "state").mkdir(parents=True, exist_ok=True)
        self.spawn(name, sys.executable, HERE.parent / "server/phone_adbd.py", "--state", d / "state",
                   "--phone", d / "phone.sock", "--control", d / "control.sock", "--adb", d / "adb.sock")

    def stop(self, name):
        child = next(c for c in self.children if c[0] == name)
        child[1].terminate()
        child[1].wait(20)
        self.children.remove(child)

    def nginx(self, upstream="one"):
        (self.dir / "nginx.conf").write_text(f"""
daemon off; pid {self.dir}/nginx.pid; error_log stderr info;
events {{}}
http {{
  access_log off;
  client_body_temp_path {self.dir}/b; proxy_temp_path {self.dir}/p; fastcgi_temp_path {self.dir}/f; uwsgi_temp_path {self.dir}/u; scgi_temp_path {self.dir}/s;
  upstream phone-adb {{ server unix:{self.dir}/{upstream}/phone.sock; }}
  server {{
    listen 127.0.0.1:{TLS_PORT} ssl;
    ssl_certificate {self.dir}/tls.crt; ssl_certificate_key {self.dir}/tls.key;
    ssl_protocols TLSv1.3; ssl_verify_client optional_no_ca;
    location / {{ include {HERE.parent}/proxy.conf; }}
  }}
}}
""")
        self.spawn("nginx", "nginx", "-e", "stderr", "-p", self.dir, "-c", self.dir / "nginx.conf")

    def ctl(self, *args, check=True):
        r = sh(sys.executable, HERE.parent / "server/phoneadb.py", *args, env=self.agent, check=check, timeout=60)
        return json.loads(r.stdout) if r.stdout.startswith("{") else r.stdout.strip()

    def status(self):
        return self.ctl("status")

    # --- the agent

    def agent_adb(self, *args, check=True, **kw):
        return sh(ADB, "-s", self.serial, *args, env=self.agent, check=check, **kw).stdout.strip()

    # --- phone

    def apk(self, name="app.apk", certificate="tls.crt"):
        config = {"host": "10.0.2.2", "port": TLS_PORT, "certificates": [(self.dir / certificate).read_text()]}
        sh(HERE.parent / "stamp-apk.sh", self.a.apk, self.dir / "unsigned.apk", input=json.dumps(config))
        ks = self.dir / "test.p12"
        if not ks.exists():
            sh("keytool", "-genkeypair", "-keystore", ks, "-storetype", "PKCS12", "-storepass", "testtest", "-alias", "hermes",
               "-keyalg", "EC", "-groupname", "secp256r1", "-validity", "100", "-dname", "CN=e2e")
        sh("apksigner", "sign", "--ks", ks, "--ks-pass", "pass:testtest", "--ks-key-alias", "hermes", "--out", self.dir / name, self.dir / "unsigned.apk")
        return self.dir / name

    def dump(self):
        return self.shell(f"dumpsys activity service {SERVICE}", timeout=20)

    def screen(self):
        self.shell("uiautomator dump /sdcard/u.xml", check=False)
        return self.shell("cat /sdcard/u.xml")

    def tap(self, text, seconds=60, scroll=False):
        """A thing on the screen by its text or resource id."""
        def there():
            m = re.search(rf'<node [^>]*(?:text|resource-id|content-desc)="{re.escape(text)}"[^>]*bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"', self.screen())
            if not m and scroll:
                self.shell("input swipe 360 900 360 500 500")
            return m

        x1, y1, x2, y2 = map(int, until(f"{text!r} on the screen", seconds, there).groups())
        self.shell(f"input tap {(x1 + x2) // 2} {(y1 + y2) // 2}")

    def open_app(self):
        self.shell(f"am start -n {PKG}/.MainActivity")

    def quiet_root(self):
        """The rig needs root once to undo its closed port; adbd itself must run as on a phone, as shell."""
        self.root()
        self.shell("setprop service.adb.root 0")

    def restart(self):
        self.reboot()
        self.quiet_root()
        assert not self.open5555(), "the test's phone starts with 5555 open"

    def type_code(self, code):
        """Into the reply field of the app's notification, over Android's pairing window."""
        self.shell("cmd statusbar expand-notifications")

        def field():
            """Android folds a notification that is not the first one."""
            screen = self.screen()
            if 'text="Enter code"' in screen:
                return True
            if m := re.search(r'text="Pair with this phone".*?content-desc="Expand"[^>]*bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"', screen):
                x1, y1, x2, y2 = map(int, m.groups())
                self.shell(f"input tap {(x1 + x2) // 2} {(y1 + y2) // 2}")

        until("the notification's field", 40, field)
        self.tap("Enter code", 30)
        time.sleep(1)
        self.shell(f"input text {code}")
        self.tap("com.android.systemui:id/remote_input_send", 20)
        self.shell("cmd statusbar collapse")

    def code(self):
        return until("the code", 30, lambda: re.search(r'text="(\d{6})"', self.screen()))[1]


def test(e):
    count = 0

    def step(name, fn):
        nonlocal count
        t = time.monotonic()
        value = fn()
        count += 1
        print(f"ok   {name} ({time.monotonic() - t:.1f} s){'' if value is None else f': {value}'}", flush=True)

    def nap(seconds):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            time.sleep(min(1, max(0, end - time.monotonic())))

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
        e.quiet_root()
        assert e.shell("getprop ro.adb.secure") == "1" and not e.open5555()

    def install():
        e.adb("install", "-r", e.apk(), timeout=600)
        e.shell(f"pm grant {PKG} android.permission.POST_NOTIFICATIONS")
        e.shell("settings put global development_settings_enabled 1")
        e.open_app()
        text = until("the service", 60, lambda: (t := e.dump()) and "key: " in t and t)
        e.key = re.search(r"key: ([0-9a-f]{64})", text)[1]

    def stranger():
        until("pending key", 60, lambda: e.key in e.status()["pending"])
        s = e.status()
        assert not s["connected"] and not s["approved"], s
        until("the app says so", 30, lambda: "link: UNAPPROVED" in e.dump())
        r = subprocess.run([ADB, "connect", e.serial], env=e.agent, capture_output=True, text=True, timeout=60)
        assert "connected to" not in r.stdout.replace("failed to connect to", ""), r
        # It would go on trying, and ask for itself once it gets through.
        sh(ADB, "kill-server", env=e.agent)
        base = ["curl", "-sk", "-o", "/dev/null", "-w", "%{http_code}", f"https://127.0.0.1:{TLS_PORT}/v1/control"]
        assert sh(*base).stdout == "403" and sh(*base, "-H", "X-Client-Cert: x").stdout == "403"
        e.ctl("approve", e.key[:16], "e2e")
        until("connected", 60, lambda: e.status()["connected"])
        assert "pair it" in e.status()["personMustDo"]

    def pair():
        """As a person does it: the button, Android's settings, the code into the notification; a wrong one first."""
        e.open_app()
        e.tap("Pair")
        e.tap("Wireless debugging", 60, scroll=True)
        e.tap("Use wireless debugging")
        e.tap("android:id/alwaysUse")
        e.tap("android:id/button1")
        e.tap("Pair device with pairing code")
        code = e.code()
        e.type_code("%06d" % ((int(code) + 1) % 1000000))
        until("the wrong code is named", 60, lambda: "That was not the code" in e.shell("dumpsys notification --noredact"))
        assert e.code() == code, "Android closed the window"
        t = time.monotonic()
        e.type_code(code)
        until("adb open", 90, lambda: e.status()["adb"])
        seconds = time.monotonic() - t
        opened()
        assert e.shell(f"dumpsys deviceidle whitelist | grep {PKG}"), "no battery exemption"
        return f"adb open {seconds:.0f} s after the code"

    def opened():
        """What every recovery has to leave behind."""
        until("wireless debugging off", 30, lambda: e.setting("adb_wifi_enabled") == "0" and e.tls_port() == 0)
        assert e.setting("adb_enabled") == "1" and e.setting("adb_allowed_connection_time") == "0"
        s = e.status()
        assert s["adb"] and s["personMustDo"] is None and s["phone"]["lastRecovery"]["ok"], s
        assert "nonce" not in e.dump()

    def agent():
        """The agent's own key: the phone asks once, a person says yes, then it is ordinary adb."""
        r = subprocess.run([sys.executable, HERE.parent / "server/phoneadb.py", "connect"], env=e.agent, capture_output=True, text=True, timeout=60)
        assert r.returncode == 1 and "somebody has to answer there" in r.stderr, r
        assert e.ctl("connect", check=False) == "", "asked twice"
        e.tap("android:id/alwaysUse")
        e.tap("android:id/button1")
        until("agent let in", 60, lambda: e.agent_adb("get-state", check=False) == "device")
        return works()

    def works():
        until("agent's adb", 90, lambda: e.ctl("connect") == e.serial and e.agent_adb("shell", "echo hi", timeout=20) == "hi")
        who = e.agent_adb("shell", "id -un")
        assert who == "shell", who
        big = e.dir / "big"
        if not big.exists():
            big.write_bytes(os.urandom(30_000_000))
        t = time.monotonic()
        e.agent_adb("push", big, "/data/local/tmp/big")
        up = time.monotonic() - t
        t = time.monotonic()
        e.agent_adb("pull", "/data/local/tmp/big", e.dir / "back")
        down = time.monotonic() - t
        assert (e.dir / "back").read_bytes() == big.read_bytes()
        return f"30 MB pushed in {up:.1f} s, pulled in {down:.1f} s"

    def update():
        """The app replaced through its own tunnel, which ends while adb waits for the answer."""
        e.agent_adb("install", "-r", e.apk(), check=False, timeout=300)
        until("app back", 120, lambda: e.status()["adb"])
        (e.dir / "update.log").write_text(e.adb("logcat", "-d", timeout=60, errors="replace"))
        return works()

    def restarted():
        def run():
            before = e.status()["phone"]["lastRecovery"]["time"]
            e.restart()
            nap(15)
            assert not e.shell(f"pidof {PKG}", check=False) and not e.open5555(), "worked before the first unlock"
            t = time.monotonic()
            e.unlock()
            until("adb open by itself", 240, lambda: (s := e.status())["adb"] and s["phone"]["lastRecovery"]["time"] > before)
            seconds = time.monotonic() - t
            opened()
            assert PKG not in e.shell("dumpsys activity activities | grep ResumedActivity", check=False), "an activity was opened"
            return f"open {seconds:.0f} s after the unlock; {works()}"

        return run

    def idle():
        """Nothing happens while it is open."""
        last = e.status()["phone"]["lastRecovery"]
        nap(60)
        assert e.status()["phone"]["lastRecovery"] == last and e.setting("adb_wifi_enabled") == "0"

    def server_restart():
        e.stop("one")
        nap(5)
        e.daemon("one")
        t = time.monotonic()
        until("phone back", 60, lambda: e.status()["connected"])
        back = time.monotonic() - t
        return f"back after {back:.0f} s; {works()}"

    def other_network():
        """Wi-Fi goes, mobile data carries on, 5555 stays."""
        e.shell("svc data enable; svc wifi disable")
        until("Wi-Fi off", 30, lambda: "Wifi is disabled" in e.shell("cmd wifi status"))
        t = time.monotonic()
        until("phone back", 120, lambda: e.status()["adb"])
        back = time.monotonic() - t
        out = works()
        since = e.status()["since"]
        e.shell("svc wifi enable")
        # Android moves to it a few seconds after it is connected, which cuts what runs in the tunnel.
        until("tunnel over Wi-Fi", 120, lambda: (s := e.status())["adb"] and s["since"] > since)
        return f"over mobile data after {back:.0f} s; {out}; and back on Wi-Fi: {works()}"

    def no_network():
        e.shell("svc wifi disable; svc data disable")
        nap(20)
        assert not e.status()["connected"]
        e.shell("svc data enable; svc wifi enable")
        t = time.monotonic()
        until("phone back", 120, lambda: e.status()["adb"])
        return f"back after {time.monotonic() - t:.0f} s; {works()}"

    def later_wifi():
        """The restart happened away from Wi-Fi: the status says so, over mobile data."""
        e.shell("svc wifi disable")
        nap(15)  # Android writes settings to disk with a delay
        e.restart()
        e.unlock()
        s = until("state over mobile data", 240, lambda: (s := e.status())["connected"] and s["phone"]["state"] == "no-wifi" and s)
        assert not s["adb"] and e.setting("adb_wifi_enabled") == "0", s
        t = time.monotonic()
        e.shell("svc wifi enable")
        until("adb open", 240, lambda: e.status()["adb"])
        opened()
        return f"{time.monotonic() - t:.0f} s after Wi-Fi came; {works()}"

    def refused_wifi():
        """A network Android was not told about: the question stays unanswered, then a yes and `Try again`."""
        e.shell("cmd statusbar collapse")
        e.restart()
        e.root()
        e.shell("rm -f /data/misc/adb/adb_temp_keys.xml")
        e.reboot()
        e.quiet_root()
        e.unlock()
        s = until("the need is named", 240, lambda: (s := e.status())["connected"] and s["personMustDo"] and s)
        return s["personMustDo"]

    def refused_wifi_yes():
        e.tap("android:id/alwaysUse")
        e.tap("android:id/button1")
        until("adb open", 180, lambda: e.status()["adb"])
        opened()

    def impostor():
        """Another app has port 5555 and answers there: it gets no login, neither the app's nor the agent's."""
        e.restart()
        e.root()
        e.shell("rm -f /data/local/tmp/got; touch /data/local/tmp/got; chmod 666 /data/local/tmp/got")
        # An app's uid, outside adbd's process group, which ends with adbd; it answers with what it gets, which looks like adb.
        (e.dir / "impostor.sh").write_text("""echo $$ > /sys/fs/cgroup/cgroup.procs
echo $$ > /data/local/tmp/impostor.pid
exec su 10999 nc -s 127.0.0.1 -p 5555 -L tee -a /data/local/tmp/got
""")
        e.adb("push", e.dir / "impostor.sh", "/data/local/tmp/impostor.sh")
        e.shell("setsid sh /data/local/tmp/impostor.sh > /dev/null 2>&1 < /dev/null &", check=False)
        until("the impostor listens", 20, lambda: ":5555 " in e.shell("ss -ltn"))
        e.shell("setprop service.adb.root 0")
        e.unlock()
        s = until("the app has noticed", 240, lambda: (s := e.status())["connected"] and "another app" in s["phone"]["lastRecovery"]["text"] and s)
        assert not s["adb"] and e.setting("adb_wifi_enabled") == "0", s
        r = subprocess.run([ADB, "connect", e.serial], env=e.agent, capture_output=True, text=True, timeout=60)
        assert "device" != e.agent_adb("get-state", check=False), r
        got = e.shell("strings /data/local/tmp/got")
        assert "CNXN" in got and "AUTH" not in got, got
        e.root()
        e.shell("kill $(cat /data/local/tmp/impostor.pid)")
        e.shell("setprop service.adb.root 0")
        until("adb open", 240, lambda: e.status()["adb"])
        opened()
        return s["phone"]["lastRecovery"]["text"]

    def quiet_session():
        """Longer than the pauses of the server's empty frames."""
        works()
        t = time.monotonic()
        assert e.agent_adb("shell", "sleep 300; echo still", timeout=400) == "still"
        return f"{time.monotonic() - t:.0f} s"

    def killed():
        """The app dies in the middle of an attempt: Wireless debugging does not stay on."""
        e.restart()
        e.unlock()
        until("wireless debugging on", 240, lambda: e.setting("adb_wifi_enabled") == "1")
        e.shell(f"am crash {PKG}")
        until("adb open", 300, lambda: e.status()["adb"])
        opened()
        works()

    def developer_off():
        e.shell("settings put global development_settings_enabled 0")
        s = until("the need is named", 60, lambda: (s := e.status())["personMustDo"] and s)
        assert "Build number" in s["personMustDo"], s
        e.shell("settings put global development_settings_enabled 1")
        until("adb open", 120, lambda: e.status()["adb"])

    def switched_off():
        # A notification that slides in over the switch would get the tap.
        e.shell("settings put global heads_up_notifications_enabled 0")
        # With USB, which the emulator lacks, adbd does not open 5555 when it is told to go back to USB.
        # Not through `adb root`, which restarts adbd: the app would be opening 5555 just then.
        e.shell("su 0 setprop service.adb.listen_addrs vsock:5555; input keyevent KEYCODE_WAKEUP")
        assert e.shell("getprop service.adb.listen_addrs") == "vsock:5555" and e.status()["adb"]
        e.open_app()
        e.tap("Phone adb")
        until("5555 closed", 60, lambda: e.shell("echo up", timeout=10) == "up" and not e.open5555())
        until("phone gone", 30, lambda: not e.status()["connected"])
        assert e.setting("adb_wifi_enabled") == "0"
        until("the service ended", 30, lambda: "ServiceRecord" not in e.shell(f"dumpsys activity services {SERVICE}"))
        until("the app says so", 30, lambda: "adb: switched off" in e.screen())
        e.shell("su 0 setprop service.adb.listen_addrs ''")
        e.tap("Phone adb")
        until("adb open", 180, lambda: e.status()["adb"])
        opened()
        return works()

    def other_instance():
        """The app of one server does not talk to another one, and its key opens nothing there."""
        e.stop("nginx")
        e.daemon("two")
        e.nginx("two")
        until("refused by the other", 90, lambda: "link: UNAPPROVED" in e.dump())
        e.stop("nginx")
        (e.dir / "tls.crt").rename(e.dir / "one.crt")
        (e.dir / "tls.key").rename(e.dir / "one.key")
        e.tls()
        e.nginx("one")
        nap(20)
        assert not e.status()["connected"], "the app accepted another certificate"
        e.stop("nginx")
        (e.dir / "one.crt").replace(e.dir / "tls.crt")
        (e.dir / "one.key").replace(e.dir / "tls.key")
        e.nginx("one")
        until("back at its own", 330, lambda: e.status()["adb"])

    def revoked():
        e.ctl("revoke", e.key[:16])
        until("cut", 30, lambda: not e.status()["connected"])
        nap(5)
        r = subprocess.run([ADB, "-s", e.serial, "shell", "echo hi"], env=e.agent, capture_output=True, text=True, timeout=60)
        assert "hi" not in r.stdout, r

    step("server up", lambda: (e.tls(), e.daemon("one"), e.nginx(), None)[-1])
    step("phone boots, 5555 closed, keys checked", phone)
    step("app installed", install)
    step("an unapproved phone gets nothing; approved it says what it needs", stranger)
    step("paired: a wrong code, then the right one", pair)
    step("the agent's own key, shell, push, pull", agent)
    step("the app updated through its own tunnel", update)
    e.shell(f"locksettings set-pin {phone_rig.PIN}")
    if "--quick" in sys.argv:  # while working on the last steps; no proof of anything
        for name, fn in (("switched off in the app and on again", switched_off), ("another server", other_instance), ("revoked", revoked)):
            step(name, fn)
        return
    for n in range(3):
        step(f"restart {n + 1}: adb back by itself", restarted())
    step("nothing happens while it is open", idle)
    step("server restarted", server_restart)
    step("Wi-Fi off, on over mobile data", other_network)
    step("no network for a while", no_network)
    step("restart without Wi-Fi, Wi-Fi later", later_wifi)
    step("Android asks about the network", refused_wifi)
    step("a late yes is enough", refused_wifi_yes)
    step("app killed during an attempt", killed)
    step("another app on port 5555", impostor)
    step("a session with nothing to say for 5 minutes", quiet_session)
    step("developer options off", developer_off)
    step("switched off in the app and on again", switched_off)
    step("another server", other_instance)
    step("revoked", revoked)
    print(f"{count} steps passed", flush=True)


def main():
    class Args:
        apk, state = Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve()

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
            (e.dir / "screen.png").write_bytes(subprocess.run([ADB, "-s", f"emulator-{rig.EMU_PORT}", "exec-out", "screencap", "-p"], env=e.env, capture_output=True, timeout=30).stdout)
        except Exception as log:
            print("no logcat:", log, flush=True)
        if "--keep" in sys.argv:
            print("kept running", flush=True)
            signal.pause()
    finally:
        sh(ADB, "kill-server", env=e.agent, check=False)
        e.close()
    sys.exit(code)


if __name__ == "__main__":
    main()
