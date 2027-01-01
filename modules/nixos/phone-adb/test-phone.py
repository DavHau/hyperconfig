"""test-phone.py HOST CERTDIR SERVERCERT [closed|adbd]: the app's side (android/.../Tunnel.kt) for the VM tests.

Instead of adbd an echo; `closed`: port 5555 is closed; `adbd`: enough of adb's protocol for `adb shell`."""
import asyncio, json, ssl, struct, sys

host, cert, server = sys.argv[1:4]
ctx = ssl.create_default_context(cafile=server)
ctx.check_hostname = False
ctx.load_cert_chain(f"{cert}/cert.pem", f"{cert}/key.pem")

async def dial(path):
    r, w = await asyncio.open_connection("127.0.0.1", 443, ssl=ctx, server_hostname=host)
    w.write(f"GET {path} HTTP/1.1\r\nHost: {host}\r\nConnection: Upgrade\r\nUpgrade: phone-adb\r\n\r\n".encode())
    head = await r.readuntil(b"\r\n\r\n")
    code = int(head.split()[1])
    if code != 101:
        print(code, flush=True)
        sys.exit(3)
    return r, w

async def frame(r):
    return await r.readexactly(struct.unpack(">I", await r.readexactly(4))[0])

def send(w, data):
    w.write(struct.pack(">I", len(data)) + data)

async def adbd(r, w):
    """No login, and each service answers with its own name."""
    rest = b""

    async def take(n):
        nonlocal rest
        while len(rest) < n:
            rest += await frame(r)
        data, rest = rest[:n], rest[n:]
        return data

    def say(what, mine, yours, data=b""):
        send(w, struct.pack("<4s5I", what, mine, yours, len(data), sum(data), int.from_bytes(what, "little") ^ 0xFFFFFFFF) + data)

    while True:
        what, theirs, _, size, _, _ = struct.unpack("<4s5I", await take(24))
        data = await take(size)
        if what == b"CNXN":
            say(b"CNXN", 0x01000001, 1 << 18, b"device::ro.product.model=stand-in;features=\0")
        elif what == b"OPEN":
            say(b"OKAY", 1, theirs)
            say(b"WRTE", 1, theirs, b"ran " + data.rstrip(b"\0") + b"\n")
        elif what == b"OKAY":
            say(b"CLSE", 1, theirs)
        elif what == b"WRTE":
            say(b"OKAY", 1, theirs)
        await w.drain()

async def stream(id):
    r, w = await dial(f"/v1/stream/{id}")
    try:
        if sys.argv[4:] == ["adbd"]:
            await adbd(r, w)
        while True:
            send(w, await frame(r))
            await w.drain()
    except (EOFError, OSError):
        w.close()

async def main():
    r, w = await dial("/v1/control")
    send(w, json.dumps({"type": "status", "version": "1", "port5555": sys.argv[4:] != ["closed"], "state": "open", "needs": None,
                        "notifications": True, "evil": "x", "lastRecovery": {"ok": True, "text": "a\nb\x1b[2J", "time": float("inf")}}).encode())
    print("up", flush=True)
    tasks = set()
    while True:
        m = json.loads(await frame(r))
        if m["type"] == "ping":
            send(w, b'{"type":"pong"}')
        elif m["type"] == "open":
            print("open", flush=True)
            tasks.add(asyncio.create_task(stream(m["id"])))
        else:
            print(m["type"], flush=True)

asyncio.run(main())
