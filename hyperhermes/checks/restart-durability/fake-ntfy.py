#!/usr/bin/env python3
"""Minimal fake ntfy server for live gateway restart tests.

GET  /<topic>/json?poll=false  -> streams JSON lines; messages POSTed to /inject/<topic> are pushed.
POST /<topic>                  -> a reply from hermes; appended to $LIVE/ntfy-out.log
POST /inject/<topic>           -> body = text of a user message to stream to subscribers.
"""
import json, os, queue, sys, threading, time, uuid
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler

LIVE = os.environ.get("LIVE", ".")
subs = []  # list of queue.Queue
lock = threading.Lock()


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def do_GET(self):
        parts = self.path.split("?")[0].strip("/").split("/")
        if len(parts) != 2 or parts[1] != "json":
            self.send_response(404); self.send_header("Content-Length", "0"); self.end_headers(); return
        topic = parts[0]
        q = queue.Queue()
        with lock:
            subs.append(q)
        self.send_response(200)
        self.send_header("Content-Type", "application/x-ndjson")
        self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()

        def chunk(obj):
            b = (json.dumps(obj) + "\n").encode()
            self.wfile.write(b"%x\r\n%s\r\n" % (len(b), b)); self.wfile.flush()
        try:
            chunk({"id": uuid.uuid4().hex[:12], "time": int(time.time()), "event": "open", "topic": topic})
            while True:
                try:
                    text = q.get(timeout=20)
                    chunk({"id": uuid.uuid4().hex[:12], "time": int(time.time()), "event": "message",
                           "topic": topic, "message": text})
                except queue.Empty:
                    chunk({"id": uuid.uuid4().hex[:12], "time": int(time.time()), "event": "keepalive", "topic": topic})
        except Exception:
            pass
        finally:
            with lock:
                if q in subs:
                    subs.remove(q)

    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(n).decode("utf-8", "replace")
        parts = self.path.strip("/").split("/")
        if parts[0] == "inject":
            with lock:
                k = len(subs)
                for q in subs:
                    q.put(body)
            out = json.dumps({"subscribers": k}).encode()
        else:
            with open(os.path.join(LIVE, "ntfy-out.log"), "a") as f:
                f.write(json.dumps({"t": time.time(), "topic": parts[0], "text": body}) + "\n")
            out = json.dumps({"id": uuid.uuid4().hex[:12], "time": int(time.time()), "event": "message"}).encode()
        self.send_response(200); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out))); self.end_headers(); self.wfile.write(out)


if __name__ == "__main__":
    ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
