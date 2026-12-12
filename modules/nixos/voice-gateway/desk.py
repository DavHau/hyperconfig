"""voice-unlock-desk: keeps the voice gateway's open unlock codes in
$XDG_RUNTIME_DIR/voice-unlock.json for the noctalia bar plugin
(./noctalia-plugin). Long-polls GET /v1/pending on som's deskPort over
yggdrasil with the voice-desk-token bearer (readable by the desktop user
only); the file (0600) holds {"requests": [{device, code, codeExpires}],
"ok": bool}. The code is never logged."""

import json
import os
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

URL = os.environ["VOICE_DESK_URL"]
TOKEN_FILE = os.environ["VOICE_DESK_TOKEN_FILE"]
OUT = Path(os.environ.get("VOICE_DESK_OUT") or Path(os.environ["XDG_RUNTIME_DIR"]) / "voice-unlock.json")


def write(data: dict) -> None:
    tmp = OUT.with_suffix(".tmp")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump(data, f)
    os.replace(tmp, OUT)


def fetch(since: int, wait: int) -> dict:
    token = Path(TOKEN_FILE).read_text().strip()
    req = urllib.request.Request(f"{URL}/v1/pending?since={since}&wait={wait}",
                                 headers={"Authorization": f"Bearer {token}"})
    with urllib.request.urlopen(req, timeout=wait + 15) as r:
        return json.load(r)


def main() -> None:
    once = "--once" in sys.argv
    since, backoff, last = -1, 1.0, None
    while True:
        try:
            v = fetch(since, 0 if once else 50)
            since, backoff = int(v.get("generation", -1)), 1.0
            now = time.time()
            reqs = [{"device": str(r["device"])[:40], "code": str(r["code"]),
                     "codeExpires": int(now + int(r["remaining"]))}
                    for r in v.get("requests", []) if str(r.get("code", "")).isdigit()]
            data = {"ok": True, "requests": reqs}
        except (urllib.error.URLError, OSError, ValueError, KeyError) as e:
            print(f"voice gateway unreachable: {type(e).__name__}", file=sys.stderr, flush=True)
            data = {"ok": False, "requests": []}
            if not once:
                time.sleep(min(backoff, 1.0))
                backoff = min(backoff * 2, 30.0)
                # Spread the retries without one long sleep.
                for _ in range(int(backoff)):
                    time.sleep(1)
        if data != last:
            write(data)
            last = data
        if once:
            return


if __name__ == "__main__":
    main()
