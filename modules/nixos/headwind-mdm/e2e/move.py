"""An enrolled phone changes to another Headwind server without a factory reset: the same rig as ./watch.py.

    python3 move.py --units DIR --agent UNSIGNED.apk --old APK-18 --apk APK-19 --state DIR

The new server knows the same hash secret, device number and agent. It runs the units of the old one, without nginx
and TLS: this proves the agent's side, ../own-server-test.nix the server's. Before the real move come the ways it can go wrong; after
each of them the old server must still manage the phone.
"""

import argparse
import hashlib
import os
import re
import signal
import sys
import time
import traceback
import urllib.error
import urllib.request

import watch
import run
from run import sh, until
from server import Server
from watch import AGENT, HERE, MDM_PORT, NUMBER, PKG, Env

sys.path.insert(0, str(HERE.parent))
import phone_access  # noqa: E402

NEW_PORT = MDM_PORT + 10
PROBE = "org.example.probe"


def url(port):
    return f"http://10.0.2.2:{port}"


def test(e, a):
    count = 0

    def step(name, fn):
        nonlocal count
        t = time.monotonic()
        value = fn()
        count += 1
        print(f"ok   {name} ({time.monotonic() - t:.1f} s){'' if value is None else f': {value}'}", flush=True)

    old = Server(a.units, e.dir / "old", MDM_PORT, url(MDM_PORT))
    new = Server(a.units, e.dir / "new", NEW_PORT, url(NEW_PORT), hash_secret=old.secret)
    e.servers = [old, new]

    def address():
        prefs = e.shell(f"cat /data/data/{AGENT}/shared_prefs/{AGENT}.helpers.PREFERENCES.xml")
        return next(line.split(">")[1].split("<")[0] for line in prefs.splitlines() if ".BASE_URL" in line.upper() and "SECONDARY" not in line.upper())

    def owner():
        assert AGENT in e.shell("dpm list-owners"), "no device owner any more"

    def reports(server, seconds=200):
        """The phone fetches a message of this server and reports there."""
        before = time.time()
        server.mdmctl("sync", NUMBER)
        until("message fetched", seconds, lambda: server.mdmctl("status", NUMBER)[0]["waiting"] == 0)
        until("report", seconds, lambda: server.seen(NUMBER) < time.time() - before + 1)
        owner()

    def manages(server):
        """Beyond a report: it removes an app, which only the device owner can."""
        e.adb("install", "-r", watch.stub(e, PROBE))
        server.mdmctl("uninstall", NUMBER, PROBE, "--person-agreed")
        until("app removed", 200, lambda: not e.shell(f"pm list packages {PROBE}"))

    def point(target):
        old.sql(f"UPDATE configurations SET newServerUrl = {'NULL' if target is None else repr(target)} WHERE name = 'agent-mode-watch'")

    def phone():
        old.start()
        e.adb("start-server")  # the emulator announces itself once; without a server it stays unseen
        e.phone_start()
        e.own(old)
        e.root()
        e.enrol(old)
        until("first report", 240, lambda: old.mdmctl("status", NUMBER)[0]["reported"]["mdmMode"])
        assert address() == url(MDM_PORT), address()
        manages(old)
        assert e.version(AGENT) == 16421, e.version(AGENT)

    def permissions():
        """Of the watch app: what is granted, and what the person can't change."""
        fixed = re.findall(r"(android\.permission\.[\w.]+): granted=\w+, flags=\[[^\]]*POLICY_FIXED", e.shell(f"dumpsys package {PKG}"))
        return {p for p, v in e.granted(PKG).items() if v}, set(fixed)

    def app():
        """The old server installs the watch app; the new one has never heard of it."""
        apks = e.dir / "apks"
        apks.mkdir(exist_ok=True)
        new_apk, e.a.apk = e.a.apk, e.a.old
        e.apk(out="pebble-link-roman-0-18.apk")
        e.a.apk = new_apk
        apk = (e.dir / "pebble-link-roman-0-18.apk").rename(apks / "pebble-link-roman-0-18.apk")
        signer = re.search(r"SHA-256 digest: ([0-9a-f]{64})", sh("apksigner", "verify", "--print-certs", apk).stdout)[1]
        old.signed_apps(apks, signer, "10.0.2.2")
        until("watch app", 400, lambda: e.version(PKG) == 18)
        want = {g.split()[-1] for g in run.GRANTS if g.startswith("pm grant")}
        until("its permissions", 120, lambda: want <= permissions()[0])
        e.app_before = permissions()
        return f"{len(e.app_before[0])} granted, {len(e.app_before[1])} fixed"

    def app_kept():
        assert PKG not in new.mdmctl("status", NUMBER)[0]["managed"]
        assert e.version(PKG) == 18, "the watch app is gone"
        granted, fixed = permissions()
        assert granted == e.app_before[0], granted ^ e.app_before[0]
        return f"{len(granted)} granted, {len(fixed)} fixed"

    def app_update():
        """`mdmctl install` of the space (../phone_access.py, from the checked APK on): no tap, and nothing granted is lost."""
        assert "REQUEST_INSTALL_PACKAGES: allow" not in e.shell(f"cmd appops get {PKG} REQUEST_INSTALL_PACKAGES")
        e.apk(out="update.apk")
        apk = e.dir / "update.apk"
        signer = re.search(r"SHA-256 digest: ([0-9a-f]{64})", sh("apksigner", "verify", "--print-certs", apk).stdout)[1]
        os.environ["MDMCTL_PSQL"] = f"{new.psql} -d hmdm"
        phone = phone_access.Phone({"number": NUMBER, "configuration": "agent-mode-watch", "managed": [], "reported": [],
                                    "files": str(new.state / "work/files"), "url": f"{new.url}/files", "checker": "", "reserveMiB": 1})
        phone.hand_over({"package": PKG, "code": 19, "signer": signer, "version": "0"}, str(apk),
                        hashlib.sha256(apk.read_bytes()).hexdigest(), apk.stat().st_size)
        until("the new version", 400, lambda: e.version(PKG) == 19)
        reports(new, 400)
        granted, fixed = permissions()
        assert e.app_before[0] <= granted, e.app_before[0] - granted
        return f"{len(granted)} granted, {len(fixed)} fixed"

    def stays(target):
        def fn():
            point(target)
            reports(old)
            for _ in range(20):
                time.sleep(1)
                assert address() == url(MDM_PORT), address()
            manages(old)
        return fn

    def unknown():
        new.start()
        new.sql(f"UPDATE devices SET number = 'somebody-else' WHERE number = '{NUMBER}'")
        stays(url(NEW_PORT))()
        new.sql(f"UPDATE devices SET number = '{NUMBER}' WHERE number = 'somebody-else'")

    def stopped():
        new.stop()
        stays(url(NEW_PORT))()

    def move():
        point(None)
        new.start()
        point(url(NEW_PORT))
        old.mdmctl("sync", NUMBER)
        until("the new address", 200, lambda: address() == url(NEW_PORT))
        until("first report at the new server", 200, lambda: new.mdmctl("status", NUMBER)[0]["reported"]["mdmMode"])
        owner()
        prefs = e.shell(f"cat /data/data/{AGENT}/shared_prefs/{AGENT}.helpers.PREFERENCES.xml")
        return "addresses kept by the agent: " + ", ".join(sorted(re.findall(r'name="[^"]*?((?:SECONDARY_)?BASE_URL)">([^<]+)<', prefs, re.I).__str__().split("), (")))

    def who_is_asked():
        """Without a restart of the agent: does its poll thread still ask the old server?"""
        old.mdmctl("sync", NUMBER)
        end = time.monotonic() + 150
        while time.monotonic() < end and old.mdmctl("status", NUMBER)[0]["waiting"]:
            time.sleep(1)
        still = old.mdmctl("status", NUMBER)[0]["waiting"] == 0
        return "the OLD server's messages still arrive" if still else "the old server's messages do not arrive"

    def restart():
        before = e.shell("cat /proc/sys/kernel/random/boot_id")
        e.adb("reboot")
        until("reboot", 180, lambda: e.shell("cat /proc/sys/kernel/random/boot_id", timeout=10) not in ("", before))
        e.booted()
        e.root()
        e.shell("input keyevent KEYCODE_WAKEUP; wm dismiss-keyguard")

    def managed():
        reports(new, 400)
        manages(new)
        assert address() == url(NEW_PORT)

    def refused():
        waiting = old.mdmctl("status", NUMBER)[0]["waiting"]
        old.mdmctl("sync", NUMBER)
        for _ in range(90):
            time.sleep(1)
        assert old.mdmctl("status", NUMBER)[0]["waiting"] == waiting + 1, "the old server's message was fetched"
        old.sql(f"DELETE FROM devices WHERE number = '{NUMBER}'")
        r = urllib.request.Request(f"http://127.0.0.1:{MDM_PORT}/rest/public/sync/configuration/{NUMBER}", headers={"X-Request-Signature": old.signature(NUMBER)})
        try:
            body = urllib.request.urlopen(r, timeout=20).read().decode()
        except urllib.error.HTTPError as err:
            body = str(err)
        assert '"status":"OK"' not in body.replace(" ", ""), body[:200]
        return body[:120]

    def old_gone():
        old.stop()
        manages(new)
        restart()
        managed()

    def back():
        """The way back is the same move the other way."""
        old.start()
        old.once("headwind-mdm-setup", "ExecStart")
        point(None)
        new.sql(f"UPDATE configurations SET newServerUrl = '{url(MDM_PORT)}' WHERE name = 'agent-mode-watch'")
        new.mdmctl("sync", NUMBER)
        until("the old address", 200, lambda: address() == url(MDM_PORT))
        restart()
        reports(old, 400)
        manages(old)

    step("enrolled at the old server, managed", phone)
    step("watch app from the old server", app)
    step("a new server that does not answer: nothing changes", stays(url(NEW_PORT)))
    step("a malformed address: nothing changes", stays("not an address"))
    step("a new server that does not know the phone: nothing changes", unknown)
    step("a new server that stopped again: nothing changes", stopped)
    step("moved", move)
    step("who is asked before a restart", who_is_asked)
    step("phone restarted", restart)
    step("managed from the new server", managed)
    step("the watch app is still there with its permissions", app_kept)
    step("its next version from the new server, without a tap", app_update)
    step("the old server is not asked any more and refuses", refused)
    step("old server gone, phone restarted: still managed", old_gone)
    step("and back", back)
    print(f"{count} steps passed", flush=True)


def main():
    p = argparse.ArgumentParser()
    for name in ("units", "agent", "apk", "old", "state"):
        p.add_argument(f"--{name}", required=True)
    a, _ = p.parse_known_args()  # the runner passes what ./watch.py needs too
    a.agent_before = a.agent  # Env.agent() installs this one
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    e = Env(a)
    e.servers = []
    code = 1
    try:
        e.tls()
        test(e, a)
        code = 0
    except Exception as err:
        print(f"FAILED: {err!r}"[:3000], flush=True)
        traceback.print_exc()
        try:
            (e.dir / "logcat.txt").write_text(e.adb("logcat", "-d", timeout=60, errors="replace"))
        except Exception as log:
            print("no logcat:", log, flush=True)
    finally:
        e.close()
        for s in e.servers:
            s.stop()
    sys.exit(code)


if __name__ == "__main__":
    main()
