"""Behaviour test for ./desk.py against a stub of the gateway's desk
listener (GET /v1/pending): the bearer is sent, the file the bar reads is
0600 and holds only well-formed codes with an absolute expiry, and a
refused/unreachable gateway leaves no code behind. Run by ./test-desk.nix."""

import json
import os
import stat
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

DESK = os.environ["DESK"]
TOKEN = "desk-secret"
seen_auth: list[str] = []
reply: dict = {}


class Stub(BaseHTTPRequestHandler):
    def do_GET(self):
        seen_auth.append(self.headers.get("Authorization", ""))
        if self.headers.get("Authorization") != f"Bearer {TOKEN}":
            self.send_response(401)
            self.end_headers()
            return
        body = json.dumps(reply).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *a):
        pass


failures = 0


def check(name, cond, detail=""):
    global failures
    if not cond:
        failures += 1
        print(f"FAIL {name} {detail}")
    else:
        print(f"ok   {name}")


def run(tmp: Path, url: str, token_file: Path) -> dict:
    out = tmp / "voice-unlock.json"
    env = dict(os.environ, VOICE_DESK_URL=url, VOICE_DESK_TOKEN_FILE=str(token_file),
               VOICE_DESK_OUT=str(out))
    p = subprocess.run([sys.executable, DESK, "--once"], env=env, capture_output=True, text=True, timeout=30)
    if "407219" in p.stdout + p.stderr or "123456" in p.stdout + p.stderr:
        check("code never logged", False, p.stderr)
    check("file mode 0600", stat.S_IMODE(out.stat().st_mode) == 0o600, oct(out.stat().st_mode))
    return json.loads(out.read_text())


def main():
    global reply
    srv = ThreadingHTTPServer(("127.0.0.1", 0), Stub)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    url = f"http://127.0.0.1:{srv.server_address[1]}"
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        tf = tmp / "token"
        tf.write_text(TOKEN + "\n")
        reply = {"generation": 3, "requests": [
            {"device": "Living room", "code": "407219", "remaining": 42},
            {"device": "x" * 100, "code": "not-digits", "remaining": 50},
        ]}
        before = time.time()
        v = run(tmp, url, tf)
        check("bearer sent", seen_auth[-1] == f"Bearer {TOKEN}", seen_auth[-1])
        check("ok", v["ok"] is True)
        check("only digit codes", [r["code"] for r in v["requests"]] == ["407219"], v)
        exp = v["requests"][0]["codeExpires"]
        check("absolute expiry", before + 41 <= exp <= time.time() + 43, exp)
        check("device kept", v["requests"][0]["device"] == "Living room")

        reply = {"generation": 4, "requests": []}
        v = run(tmp, url, tf)
        check("closed request clears", v == {"ok": True, "requests": []}, v)

        tf.write_text("wrong")
        reply = {"generation": 5, "requests": [{"device": "d", "code": "123456", "remaining": 30}]}
        v = run(tmp, url, tf)
        check("refused -> no code", v == {"ok": False, "requests": []}, v)

        tf.write_text(TOKEN)
        srv.shutdown()
        srv.server_close()
        v = run(tmp, url, tf)
        check("unreachable -> no code", v == {"ok": False, "requests": []}, v)
    if failures:
        sys.exit(f"{failures} failure(s)")
    print("desk poller: all ok")


main()
