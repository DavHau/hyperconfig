"""End-to-end test of a watch set up through the MDM: our agent as device owner on an emulated Android 17
phone, a real Headwind server (./server.py), the watch app handed over by ../signed_apps.py and
../mdmctl.py, and the emulated watch of ../../pebble-link/e2e.

    python3 watch.py --units DIR --units-agent DIR --units-before DIR --agent UNSIGNED.apk --agent-before UNSIGNED.apk \
        --old UNSIGNED-18.apk --apk UNSIGNED.apk --state DIR

The phone is enrolled with the agent and the server settings from before (`--*-before`: `agent-mode`, versionCode 16420)
gets the new agent, and is then put on `agent-mode-watch`, as two deploys do it.

adb only plays the person at enrolment and reads what the phone shows. Not covered: GrapheneOS itself,
Bluetooth (the watch is reached by TCP), nginx in front of Headwind.
"""

import argparse
import json
import re
import signal
import subprocess
import sys
import time
import traceback
import zipfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent.parent / "pebble-link/e2e"))
import run  # noqa: E402
from run import PKG, SDK, sh, until  # noqa: E402
from server import Server  # noqa: E402

run.IMAGE = Path("system-images/android-37.0/google_apis/x86_64")
AGENT = "com.hmdm.launcher"
NUMBER = "papa-pixel10a"
LISTENER = "io.rebble.libpebblecommon.notification.LibPebbleNotificationListener"
OTHER = "coredevices.coreapp"
MDM_PORT = 19342


class Env(run.Env):
    def sign(self, unsigned, out):
        ks = self.dir / "test.p12"
        if not ks.exists():
            self.apk()
        sh("apksigner", "sign", "--ks", ks, "--ks-pass", "pass:testtest", "--ks-key-alias", "hermes", "--out", out, unsigned)
        return out

    def agent(self, secret, unsigned=None):
        """As ../agent-sign.nix does it, with a key of the test."""
        tmp = self.dir / "agent-unsigned.apk"
        tmp.write_bytes(Path(unsigned or self.a.agent_before).read_bytes())
        with zipfile.ZipFile(tmp, "a", compression=zipfile.ZIP_DEFLATED) as z:
            z.writestr("hyper-secrets.properties", f"request_signature={secret}\nlibrary_api_key=00\n")
        return self.sign(tmp, self.dir / "agent.apk")

    def root(self):
        self.adb("root", check=False)
        until("adb root", 60, lambda: self.shell("id -u", timeout=10) == "0")

    def german(self):
        self.root()
        self.shell("setprop persist.sys.locale de-DE")
        before = self.shell("cat /proc/sys/kernel/random/boot_id")
        self.adb("reboot")
        until("reboot", 180, lambda: self.shell("cat /proc/sys/kernel/random/boot_id", timeout=10) not in ("", before))
        self.booted()
        self.root()

    def own(self, server):
        """Android assumes accounts until it has counted them, some time after the boot, and refuses until then."""
        self.adb("install", "-r", self.agent(server.secret), timeout=300)
        until("device owner", 120, lambda: "Success" in self.shell(f"dpm set-device-owner --user 0 {AGENT}/.AdminReceiver"))
        assert AGENT in self.shell("dpm list-owners")

    def enrol(self, server):
        init = {"com.hmdm.BASE_URL": server.url, "com.hmdm.SECONDARY_BASE_URL": server.url, "com.hmdm.SERVER_PROJECT": "", "com.hmdm.DEVICE_ID": NUMBER}
        (self.dir / "init.json").write_text(json.dumps(init))
        self.adb("push", self.dir / "init.json", "/sdcard/Download/hmdm_init.json")
        self.shell(f"appops set {AGENT} MANAGE_EXTERNAL_STORAGE allow")
        self.shell("input keyevent KEYCODE_WAKEUP; wm dismiss-keyguard")
        self.shell(f"am start -W -n {AGENT}/.ui.MainActivity")

    def version(self, package):
        m = re.search(r"versionCode=(\d+)", self.shell(f"dumpsys package {package}"))
        return int(m[1]) if m else None

    def granted(self, package):
        out = self.shell(f"dumpsys package {package}")
        return {k: v == "true" for k, v in re.findall(r"^\s+(android\.permission\.[\w.]+): granted=(true|false)", out[out.index("runtime permissions:"):], re.M)}

    def screen(self, name):
        """The texts on the screen, and a picture next to them."""
        self.shell("uiautomator dump /sdcard/u.xml")
        xml = self.shell("cat /sdcard/u.xml").replace("\u00ad", "")  # soft hyphens in long German words
        (self.dir / f"{name}.xml").write_text(xml)
        with open(self.dir / f"{name}.png", "wb") as f:
            subprocess.run([SDK / "platform-tools/adb", "-s", f"emulator-{run.EMU_PORT}", "exec-out", "screencap", "-p"], stdout=f, env=self.env, timeout=60)
        return xml

    def texts(self, name):
        return [t for t in re.findall(r' text="([^"]+)"', self.screen(name))]

    def tap(self, text, seconds=30):
        def there():
            return re.search(rf'text="{re.escape(text)}"[^>]*bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"', self.screen("tap"))

        x1, y1, x2, y2 = map(int, until(f"{text!r} on the screen", seconds, there).groups())
        self.shell(f"input tap {(x1 + x2) // 2} {(y1 + y2) // 2}")


def stub(e, package):
    """An app with that package name and nothing in it."""
    d = e.dir / package
    d.mkdir(exist_ok=True)
    (d / "AndroidManifest.xml").write_text(
        f'<manifest xmlns:android="http://schemas.android.com/apk/res/android" package="{package}">'
        '<uses-sdk android:minSdkVersion="26" android:targetSdkVersion="34"/><application android:hasCode="false"/></manifest>')
    tools = max((SDK / "build-tools").iterdir())
    sh(tools / "aapt2", "link", "--manifest", d / "AndroidManifest.xml", "-I", max((SDK / "platforms").iterdir()) / "android.jar",
       "--version-code", "1", "--version-name", "1", "-o", d / "u.apk")
    return e.sign(d / "u.apk", d / "s.apk")


def test(e, a):
    count = 0

    def step(name, fn):
        nonlocal count
        t = time.monotonic()
        value = fn()
        count += 1
        print(f"ok   {name} ({time.monotonic() - t:.1f} s){'' if value is None else f': {value}'}", flush=True)

    new = a.apk  # run.Env.apk() stamps what a.apk names, and release() changes that
    server = e.server = Server(a.units_before, e.dir / "mdm", MDM_PORT, f"http://10.0.2.2:{MDM_PORT}")
    apks = e.dir / "apks"
    apks.mkdir(exist_ok=True)

    def signer():
        out = sh("apksigner", "verify", "--print-certs", e.dir / "app.apk").stdout
        return re.search(r"SHA-256 digest: ([0-9a-f]{64})", out)[1]

    def release(unsigned, code):
        e.a.apk = unsigned
        e.apk(out=f"pebble-link-roman-0-{code}.apk")
        (e.dir / f"pebble-link-roman-0-{code}.apk").rename(apks / f"pebble-link-roman-0-{code}.apk")
        server.signed_apps(apks, signer(), "10.0.2.2")
        assert status()["managed"][PKG]["wanted"].endswith(f"-{code}"), status()["managed"]

    def status():
        return server.mdmctl("status", NUMBER)[0]

    def servers():
        e.tls()
        e.apk()
        e.linkd_start()
        e.nginx_start()
        server.start()

    def phone():
        e.adb("start-server")  # the emulator announces itself once; without a server it stays unseen
        e.phone_start()
        e.own(server)
        e.german()
        return e.shell("getprop ro.build.version.release") + " " + e.shell("getprop persist.sys.locale")

    def enrol():
        e.adb("install", stub(e, OTHER))
        e.enrol(server)
        until("first report", 180, lambda: status()["reported"]["mdmMode"])
        s = status()
        return s["reported"]

    def undisturbed():
        """The watch app is there to be handed out, but not to this phone."""
        e.a.apk = a.old
        e.apk(out="pebble-link-roman-0-18.apk")
        (e.dir / "pebble-link-roman-0-18.apk").rename(apks / "pebble-link-roman-0-18.apk")
        server.signed_apps(apks, signer(), "10.0.2.2")
        server.mdmctl("sync", NUMBER)
        until("message fetched", 120, lambda: status()["waiting"] == 0)
        for _ in range(30):
            time.sleep(1)
            assert not e.shell(f"pm list packages {PKG}")
        assert e.version(AGENT) == 16420 and not status()["present"]
        (apks / "pebble-link-roman-0-18.apk").unlink()

    def agent_first():
        """The first deploy: the new agent, the phone stays on its configuration."""
        files = server.state / "work/files"
        out = e.agent(server.secret, a.agent)
        name = Path(a.agent).name.replace("-unsigned", "")
        (files / name).write_bytes(out.read_bytes())
        server.units = Path(a.units_agent)
        server.once("headwind-mdm-setup", "ExecStart")
        assert status()["configuration"] == "agent-mode"
        server.mdmctl("sync", NUMBER)
        until("agent updated", 300, lambda: e.version(AGENT) == 16421)
        t = time.monotonic()
        until("agent runs again", 120, lambda: e.shell(f"pidof {AGENT}", check=False))
        now = time.time()
        server.mdmctl("sync", NUMBER)
        until("message fetched", 150, lambda: status()["waiting"] == 0)
        until("report", 150, lambda: server.seen(NUMBER) < time.time() - now)
        assert AGENT in e.shell("dpm list-owners") and not e.shell(f"pm list packages {PKG}")
        return f"device owner and number kept, running again after {time.monotonic() - t:.0f} s at most, reports {status()['managed'][AGENT]}"

    def switched():
        """The second one puts it on the other configuration."""
        server.units = Path(a.units)
        server.once("headwind-mdm-setup", "ExecStart")
        assert status()["configuration"] == "agent-mode-watch" and status()["waiting"] == 1
        until("message fetched", 150, lambda: status()["waiting"] == 0)

    def other_app():
        server.mdmctl("sync", NUMBER)  # it reports after a configuration update, not when an app comes
        until("the other app in the report", 240, lambda: status()["present"][OTHER])
        present = status()["present"]
        assert [k for k, v in present.items() if v] == [OTHER], present
        info = json.loads(server.sql(f"SELECT infojson FROM devices WHERE number = '{NUMBER}'"))
        listed = {x["pkg"] for x in info["applications"]}
        wanted = {AGENT, *status()["managed"], *present}
        assert listed <= wanted, listed - wanted
        server.mdmctl("uninstall", NUMBER, OTHER, "--person-agreed")
        until("the other app gone", 150, lambda: not e.shell(f"pm list packages {OTHER}"))
        return f"the report names only {sorted(listed)}"

    def silent():
        release(a.old, 18)
        until("app installed", 400, lambda: e.version(PKG) == 18)
        assert "PackageInstaller" not in e.shell("dumpsys activity activities | grep ResumedActivity", check=False)
        return e.shell(f"dumpsys package {PKG} | grep installerPackageName")

    def update():
        release(new, 19)
        until("app updated", 400, lambda: e.version(PKG) == 19)

    def no_way_back():
        """What the phone has already is newer than what the server offers: nothing happens."""
        kept = apks / "pebble-link-roman-0-19.apk"
        kept.rename(e.dir / "kept.apk")
        server.signed_apps(apks, signer(), "10.0.2.2")
        server.mdmctl("sync", NUMBER)
        until("message fetched", 120, lambda: status()["waiting"] == 0)
        for _ in range(30):
            time.sleep(1)
            assert e.version(PKG) == 19
        (e.dir / "kept.apk").rename(kept)
        server.signed_apps(apks, signer(), "10.0.2.2")

    def permissions():
        want = {g.split()[-1] for g in run.GRANTS if g.startswith("pm grant")} | {"android.permission.ACCESS_COARSE_LOCATION"}
        until("all grants", 120, lambda: all(e.granted(PKG).get(p) for p in want))
        have = e.granted(PKG)
        # Android's own, not fixed: the local network, for an older targetSdk
        android = {"android.permission.ACCESS_LOCAL_NETWORK"}
        assert {p for p, v in have.items() if v} - want <= android, have
        fixed = set(re.findall(r"(android\.permission\.[\w.]+): granted=\w+, flags=\[[^\]]*POLICY_FIXED", e.shell(f"dumpsys package {PKG}")))
        assert fixed == want, fixed ^ want
        for p in ("RECORD_AUDIO", "READ_CONTACTS", "READ_CALENDAR", "WRITE_CALENDAR", "READ_CALL_LOG", "READ_PHONE_STATE"):
            assert have.get(f"android.permission.{p}") is False, (p, have)
        return "not granted, his choice: " + ", ".join(sorted(p.rsplit(".", 1)[1] for p, v in have.items() if not v))

    def sync():
        server.mdmctl("sync", NUMBER)
        until("message fetched", 150, lambda: status()["waiting"] == 0)
        for _ in range(8):  # the agent applies it after it fetched it
            time.sleep(1)

    def his_choice():
        """In the phone's settings, by hand; what he chose survives the agent's next update."""
        mic = "android.permission.RECORD_AUDIO"

        def choose(button):
            e.shell("input keyevent KEYCODE_WAKEUP; wm dismiss-keyguard")
            e.shell(f"am start -a android.intent.action.MANAGE_APP_PERMISSIONS --es android.intent.extra.PACKAGE_NAME {PKG} -f 0x10008000")
            for _ in range(6):
                if "Mikrofon" in e.texts("permissions"):
                    break
                e.shell("input swipe 360 1000 360 500 300")
            e.tap("Mikrofon")
            until(button, 30, lambda: button in e.texts("microphone"))
            e.tap(button)

        choose("Zugriff nur während der Nutzung der App zulassen")
        until("granted by him", 30, lambda: e.granted(PKG)[mic])
        sync()
        assert e.granted(PKG)[mic], "the agent took it back"
        choose("Nicht zulassen")
        until("taken back by him", 30, lambda: not e.granted(PKG)[mic])
        sync()
        assert not e.granted(PKG)[mic], "the agent granted it again"

    def shorter_list():
        """What a list granted and the next one does not is taken back, and comes again with it."""
        post = "android.permission.POST_NOTIFICATIONS"
        where = "name = 'grant_permissions'"
        before = server.sql(f"SELECT value FROM configurationApplicationSettings WHERE {where}")
        server.sql(f"UPDATE configurationApplicationSettings SET value = '{before.replace(post, 'android.permission.NONE')}' WHERE {where}")
        sync()
        until("taken back", 30, lambda: not e.granted(PKG)[post])
        server.once("headwind-mdm-setup", "ExecStart")
        until("granted again", 150, lambda: e.granted(PKG)[post])
        permissions()

    def start():
        e.shell("input keyevent KEYCODE_HOME")
        assert not e.shell(f"pidof {PKG}", check=False), "it runs already"
        e.ctl("expect", server.mdmctl("expect", NUMBER, PKG)["sha256"])
        until("message fetched", 120, lambda: status()["waiting"] == 0)
        server.mdmctl("start", NUMBER, PKG)
        until("app on the screen", 120, lambda: PKG in e.shell("dumpsys activity activities | grep ResumedActivity", check=False))
        time.sleep(1)
        return e.texts("first-start")

    def proven():
        def key():
            found = [k for k, p in e.ctl("devices")["pending"].items() if p["proven"]]
            return found[0] if len(found) == 1 else None

        k = until("proven key", 400, key)
        shown = re.search(r"key: ([0-9a-f]{64})", e.shell(f"dumpsys activity service {run.SERVICE}"))[1]
        assert k == shown, (k, shown)
        e.ctl("approve", k, "--name", "test")
        until("connected", 400, lambda: e.ctl("devices")["connected"])

        def on_phone():
            """Android's files that hold the token; where it keeps managed configurations differs by version."""
            *files, end = e.shell(f"grep -rlF {token} /data/system /data/system_de /data/system_ce /data/data/{AGENT} 2>/dev/null; echo end").split()
            assert end == "end", end
            return files

        token = server.sql("SELECT value FROM deviceApplicationSettings WHERE name = 'enrollToken'")
        assert len(token) == 64, len(token)
        held = until("the token on the phone", 30, on_phone)
        server.mdmctl("forget", NUMBER, PKG)
        until("token gone from the phone", 150, lambda: not on_phone())
        return f"it was in {held}, and is gone after `forget`"

    def watch():
        e.watch_start()
        e.tether()
        w = e.ctl("add-emulator", f"127.0.0.1:{run.WATCH_PORT + 1}")
        assert w["state"] == "connected", w
        assert e.connected()
        return f"{w['name']} {w['firmware']}"

    def fetched():
        until("message fetched", 120, lambda: status()["waiting"] == 0)

    def battery():
        fetched()
        assert PKG not in e.shell("dumpsys deviceidle whitelist"), "exempt without a tap"
        e.shell("input keyevent KEYCODE_HOME")
        server.mdmctl("screen", NUMBER, PKG, "battery")
        texts = until("the question", 120, lambda: (t := e.texts("battery")) and "Zulassen" in t and t)
        e.tap("Zulassen")
        until("exempt", 30, lambda: PKG in e.shell("dumpsys deviceidle whitelist"))
        return texts

    def notifications():
        def allowed():
            return LISTENER in e.shell("settings get secure enabled_notification_listeners")

        assert not allowed()
        fetched()
        server.mdmctl("screen", NUMBER, PKG, "notifications", "--listener", LISTENER)
        first = until("the screen", 120, lambda: (t := e.texts("notifications")) and any("enachrichtigung" in x for x in t) and t)
        print("     first screen:", first, flush=True)
        switch = "Benachrichtigungszugriff erlauben"
        e.tap(switch)
        time.sleep(1)
        second = e.texts("notifications-ask")
        print("     second screen:", second, flush=True)
        e.tap("Zulassen")
        until("listener on", 30, allowed)
        return f"tap {switch!r}, then 'Zulassen'"

    def still():
        e.shell("input keyevent KEYCODE_HOME")
        until("still connected", 60, e.connected)
        return json.dumps(status()["managed"][PKG])

    step("servers up", servers)
    step("phone boots, our agent is device owner, German", phone)
    step("the agent reports", enrol)
    step("before: nothing of the watch app reaches this phone", undisturbed)
    step("the agent updates itself", agent_first)
    step("put on the other configuration", switched)
    step("another Pebble app is seen and removed", other_app)
    step("watch app installed without a tap", silent)
    step("and updated", update)
    step("never back to an older version", no_way_back)
    step("its permissions: the list, nothing else", permissions)
    step("microphone: he allows it and takes it back", his_choice)
    step("a shorter list", shorter_list)
    step("started from the server", start)
    step("the key is proven by the token, approved, connected", proven)
    step("watch connected", watch)
    step("battery: one tap", battery)
    step("notifications", notifications)
    step("all still there", still)
    if a.then:
        a.then(e, server, step)
    print(f"{count} steps passed", flush=True)


def main(then=None, more=lambda p: None):
    p = argparse.ArgumentParser()
    p.add_argument("--units", required=True, help="directory with unit-<name> links, see server.py")
    p.add_argument("--units-before", required=True, help="the same of the version before")
    p.add_argument("--units-agent", required=True, help="the same with the new agent, the phone still on agent-mode")
    p.add_argument("--agent", required=True, help="unsigned agent")
    p.add_argument("--agent-before", required=True, help="unsigned agent, versionCode 16420")
    p.add_argument("--old", required=True, help="unsigned, unstamped watch app, versionCode 18")
    p.add_argument("--apk", required=True, help="the same, 19")
    p.add_argument("--state", required=True)
    p.add_argument("--keep", action="store_true")
    more(p)
    a = p.parse_args()
    a.then = then
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    e = Env(a)
    e.server = None
    code = 1
    try:
        test(e, a)
        code = 0
    except Exception as err:
        print(f"FAILED: {err!r}"[:3000], flush=True)
        traceback.print_exc()
        try:
            e.screen("failed")
            (e.dir / "logcat.txt").write_text(e.adb("logcat", "-d", timeout=60, errors="replace"))
        except Exception as log:
            print("no logcat:", log, flush=True)
        if a.keep:
            print("kept running", flush=True)
            signal.pause()
    finally:
        e.close()
        if e.server:
            e.server.stop()
    sys.exit(code)


if __name__ == "__main__":
    main()
