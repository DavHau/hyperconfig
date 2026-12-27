#!/usr/bin/env python3
"""pebble-emu: headless Pebble Time 2 (platform emery) on upstream's QEMU.

  pebble-emu run   [--images DIR]      run in the foreground (use a systemd unit)
  pebble-emu wait                      block until the firmware is up
  pebble-emu screenshot FILE.png
  pebble-emu button back|up|select|down [--hold MS] [--times N]
  pebble-emu heart-rate BPM [--quality -1..4]
  pebble-emu health steps|active-seconds|resting-kcal|active-kcal|distance-m|sleep-s|deep-sleep-s VALUE
  pebble-emu battery PERCENT [--charging]
  pebble-emu bt connected|disconnected     what apps are told; the session stays
  pebble-emu tap x|y|z  /  peek on|off  /  time-format 12|24
  pebble-emu touch X Y [X2 Y2]
  pebble-emu reset | stop | status

State (flash with apps and settings, sockets, logs) lives in --state / $PEBBLE_EMU_STATE.
Ports are --port-base / $PEBBLE_EMU_PORT_BASE (default 12344) on 127.0.0.1:
  base+0  emulated hardware (libpebble2 QEMU framing); this tool uses it, one client at a time
  base+1  firmware console, which carries the Pebble protocol; the phone app connects here
"""
import argparse, json, os, re, shutil, socket, struct, sys, time

BUTTONS = {"back": 0, "up": 1, "select": 2, "down": 3}
HEALTH = {"steps": 0, "active-seconds": 1, "resting-kcal": 2, "active-kcal": 3,
          "distance-m": 4, "sleep-s": 5, "deep-sleep-s": 6}
QEMU = os.environ.get("PEBBLE_QEMU", "qemu-pebble")
IMAGES = os.environ.get("PEBBLE_EMU_IMAGES", "")
READY = b"Ready for communication"


def hw(a, *frames, gap=0.0):
    """Send frames to the emulated hardware port."""
    with socket.create_connection(("127.0.0.1", a.port_base), timeout=5) as s:
        for i, (proto, payload) in enumerate(frames):
            if i and gap:
                time.sleep(gap)
            s.sendall(struct.pack(">HHH", 0xFEED, proto, len(payload)) + payload + b"\xbe\xef")
        time.sleep(0.15)


class Qmp:
    def __init__(self, a):
        self.s = socket.socket(socket.AF_UNIX)
        self.s.settimeout(10)
        self.s.connect(os.path.join(a.state, "qmp.sock"))
        self.f = self.s.makefile("rw")
        self.f.readline()
        self("qmp_capabilities")

    def __call__(self, cmd, **args):
        self.f.write(json.dumps({"execute": cmd, "arguments": args}) + "\n")
        self.f.flush()
        while True:
            r = json.loads(self.f.readline())
            if "error" in r:
                sys.exit(f"{cmd}: {r['error']['desc']}")
            if "return" in r:
                return r["return"]


def log_path(a):
    return os.path.join(a.state, "console.log")


def run(a):
    os.makedirs(a.state, exist_ok=True)
    spi = os.path.join(a.state, "spi_flash.bin")
    images = a.images or IMAGES
    micro = os.path.join(images, "qemu_micro_flash.bin")
    if a.fresh or not os.path.exists(spi):
        # Sparse copy: most of the 32 MiB is erased flash.
        shutil.copyfile(os.path.join(images, "qemu_spi_flash.bin"), spi + ".new")
        os.chmod(spi + ".new", 0o600)
        os.replace(spi + ".new", spi)
        with open(os.path.join(a.state, "images"), "w") as f:
            f.write(os.path.realpath(images))
    elif not a.fresh:
        # The system resources are in the SPI flash and belong to one firmware build.
        try:
            was = open(os.path.join(a.state, "images")).read()
        except OSError:
            was = ""
        if was != os.path.realpath(images):
            sys.exit(f"{a.state} holds the flash of {was or 'another build'}; use another --state, or --fresh")
    for n in ("qmp.sock", "console.log"):
        try:
            os.unlink(os.path.join(a.state, n))
        except FileNotFoundError:
            pass
    b = a.port_base
    tcp = "server=on,wait=off,nodelay=on"
    argv = [QEMU, "-machine", "pebble-emery,audiodev=snd0", "-cpu", "cortex-m33",
            "-audiodev", "none,id=snd0", "-display", "none", "-monitor", "none",
            "-rtc", "base=localtime", "-kernel", micro,
            "-drive", f"if=mtd,format=raw,file={spi}",
            "-qmp", f"unix:{a.state}/qmp.sock,server=on,wait=off",
            "-serial", "null",
            "-serial", f"tcp:127.0.0.1:{b},{tcp}",
            "-chardev", f"socket,id=con,host=127.0.0.1,port={b + 1},{tcp},logfile={log_path(a)}",
            "-serial", "chardev:con"]
    if a.gdb:
        argv += ["-gdb", f"tcp:127.0.0.1:{b + 2}"]
    print(" ".join(argv), flush=True)
    os.execvp(QEMU, argv)


def wait(a):
    end = time.time() + a.timeout
    while time.time() < end:
        try:
            Qmp(a)  # a log without a running emulator is from an earlier run
            if READY in open(log_path(a), "rb").read():
                return
        except OSError:
            pass
        time.sleep(0.1)
    sys.exit("the firmware did not report ready")


def touch(a):
    q = Qmp(a)
    x2, y2 = (a.x2, a.y2) if a.y2 is not None else (a.x, a.y)

    def ev(x, y, *extra):
        q("input-send-event", events=[
            {"type": "abs", "data": {"axis": "x", "value": int(x / 200 * 32767)}},
            {"type": "abs", "data": {"axis": "y", "value": int(y / 228 * 32767)}}, *extra])
    btn = lambda d: {"type": "btn", "data": {"button": "left", "down": d}}
    ev(a.x, a.y, btn(True))
    for i in range(1, 11):
        time.sleep(0.02)
        ev(a.x + (x2 - a.x) * i // 10, a.y + (y2 - a.y) * i // 10)
    ev(x2, y2, btn(False))


def button(a):
    down = (8, bytes([1 << BUTTONS[a.name]]))
    for i in range(a.times):
        hw(a, down, (8, b"\0"), gap=a.hold / 1000)


def status(a):
    try:
        print(json.dumps({"qemu": Qmp(a)("query-status")["status"], "state": a.state,
                          "ready": READY in open(log_path(a), "rb").read(),
                          "hardware_port": a.port_base, "protocol_port": a.port_base + 1}))
    except OSError as e:
        sys.exit(f"not running: {e}")


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--state", default=os.environ.get("PEBBLE_EMU_STATE", os.path.expanduser("~/.local/state/pebble-emu")))
    p.add_argument("--port-base", type=int, default=int(os.environ.get("PEBBLE_EMU_PORT_BASE", 12344)))
    s = p.add_subparsers(dest="cmd", required=True)

    def cmd(name, fn):
        c = s.add_parser(name)
        c.set_defaults(fn=fn)
        return c
    c = cmd("run", run)
    c.add_argument("--images", help="directory with qemu_micro_flash.bin and qemu_spi_flash.bin")
    c.add_argument("--fresh", action="store_true", help="factory state: forget apps and settings")
    c.add_argument("--gdb", action="store_true")
    cmd("wait", wait).add_argument("--timeout", type=float, default=60)
    c = cmd("screenshot", lambda a: Qmp(a)("screendump", filename=os.path.abspath(a.file), format="png"))
    c.add_argument("file")
    c = cmd("button", button)
    c.add_argument("name", choices=BUTTONS)
    c.add_argument("--hold", type=int, default=100)
    c.add_argument("--times", type=int, default=1)
    c = cmd("heart-rate", lambda a: hw(a, (13, struct.pack(">Bb", a.bpm, a.quality))))
    c.add_argument("bpm", type=int)
    c.add_argument("--quality", type=int, default=4)
    c = cmd("health", lambda a: hw(a, (12, struct.pack(">Bi", HEALTH[a.metric], a.value))))
    c.add_argument("metric", choices=HEALTH)
    c.add_argument("value", type=int)
    c = cmd("battery", lambda a: hw(a, (5, bytes([a.percent, a.charging]))))
    c.add_argument("percent", type=int)
    c.add_argument("--charging", action="store_true")
    c = cmd("bt", lambda a: hw(a, (3, bytes([a.what == "connected"]))))
    c.add_argument("what", choices=["connected", "disconnected"])
    c = cmd("tap", lambda a: hw(a, (2, struct.pack(">Bb", "xyz".index(a.axis), 1))))
    c.add_argument("axis", choices="xyz")
    c = cmd("peek", lambda a: hw(a, (10, bytes([a.on == "on"]))))
    c.add_argument("on", choices=["on", "off"])
    c = cmd("time-format", lambda a: hw(a, (9, bytes([a.h == "24"]))))
    c.add_argument("h", choices=["12", "24"])
    c = cmd("touch", touch)
    for n in ("x", "y"):
        c.add_argument(n, type=int)
    for n in ("x2", "y2"):
        c.add_argument(n, type=int, nargs="?")
    cmd("reset", lambda a: Qmp(a)("system_reset"))
    cmd("stop", lambda a: Qmp(a)("quit"))
    cmd("status", status)
    a = p.parse_args()
    a.state = os.path.abspath(a.state)
    a.fn(a)


if __name__ == "__main__":
    main()
