"""A fake HTTPS API for ../secret-request: answers what credential it got, without echoing it.

usage: api.py <port> <cert> <key> <log>

GET /whoami: 200 {"auth": "ok"} when Authorization is "Bearer " + the content of /run/api-expected
(written by the test), else 401. GET /echo: echoes the Authorization header (to prove the agent's
copy of the reply is scrubbed). GET /redirect: 302 to https://evil.test/ (must not be followed).
POST /keys: 201 {"data": [{"key": <the content of /run/api-issued>}]}, a key the service issues.
Every request line and header is appended to <log> (the test checks that only this server got
the value).
"""
import http.server
import json
import ssl
import sys

port, cert, key, log = sys.argv[1:]


class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def _send(self, code, obj, extra=None):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        auth = self.headers.get("Authorization", "")
        with open(log, "a") as f:
            f.write(json.dumps({"host": self.headers.get("Host"), "path": self.path, "auth": auth}) + "\n")
        expected = open("/run/api-expected").read().strip()
        if self.path == "/whoami":
            ok = auth == f"Bearer {expected}"
            return self._send(200 if ok else 401, {"auth": "ok" if ok else "bad"})
        if self.path == "/echo":
            return self._send(200, {"you_sent": auth})
        if self.path == "/redirect":
            return self._send(302, {}, {"Location": "https://evil.test/steal"})
        self._send(404, {})


def issue(self):
    self.rfile.read(int(self.headers.get("Content-Length") or 0))
    self._send(201, {"data": [{"key": open("/run/api-issued").read().strip()}]}, {"Location": "/keys/1"})


H.do_POST = issue

ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(cert, key)
srv = http.server.ThreadingHTTPServer(("127.0.0.1", int(port)), H)
srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
srv.serve_forever()
