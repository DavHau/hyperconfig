"""Stand-in for the sites and the residential proxy of the web-extract check.

One HTTP server on 127.0.0.1:<port> (argv[1]); every request comes in
absolute-URI form (http://<host>/<path>), because the check's worker shim
sends even the "direct" fetches to it as a plain proxy. A request with
Proxy-Authorization (the residential proxy's Basic username: `<cc>` or
`<cc>-session-<id>`) is one through the residential proxy; one without is
the direct fetch from this host's IP. Each request is logged to argv[2]
as `direct <host><path>` or `proxy <username> <host><path>`.

Sites, by host:
  blocked.co.th, forbidden.example.com, open.example.org (any path):
      direct: blocked.co.th a Cloudflare challenge (403), forbidden.example
      a plain 403, open.example a page; through the proxy: a page naming
      the username;
  wall.de           a DataDome block page, direct and through the proxy;
  missing.co.th     404 both ways;
  busy.example.net  429 both ways;
  broke.co.uk       direct 403; the proxy answers 402 (traffic used up) as
                    the real gateway does for plain http
                    (X-Residential-Proxy-Error);
  big.example.com   a 6 MB page (over the proxy's 5 MB cap);
  down.example.com  503 behind Cloudflare (Server, CF-Ray), plain body: the
                    origin is down, not a block (no proxy retry);
  fenced.example.com direct 403; the proxy refuses it itself (403 with
                    X-Residential-Proxy-Error, as the gateway's "Target Not
                    Allowed"), as it does any plain-http URL on port 8080;
  CONNECT (https through the proxy): 402 for broke.co.uk, else 403 (the
                    gateway's refusal of a tunnel; no TLS here);
  html.duckduckgo.com, www.google.com: a challenge both ways (a search
                    engine; the plugin must never send it to the proxy).
"""
import base64
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit

LOG = sys.argv[2]
TEXT = ("This is the readable article body of a test page. " * 20).strip()
CHALLENGE = (b"<html><head><title>Just a moment...</title></head><body>"
             b"<div id='cf-browser-verification'>Enable JavaScript and cookies to continue</div>"
             b"<script>window._cf_chl_opt={}</script></body></html>")
DATADOME = (b"<html><head><title>blocked</title></head><body>"
            b"<script src='https://geo.captcha-delivery.com/captcha/'></script></body></html>")


def page(label):
    return (f"<html><head><title>{label}</title></head><body><article><h1>{label}</h1>"
            f"<p>{label}</p><p>{TEXT}</p></article></body></html>").encode()


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"

    def log_message(self, *a):
        pass

    def answer(self, status, body=b"", headers=()):
        self.send_response(status)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        for k, v in headers:
            self.send_header(k, v)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_CONNECT(self):
        host = self.path.rsplit(":", 1)[0]
        auth = self.headers.get("Proxy-Authorization", "")
        user = base64.b64decode(auth[6:]).decode().partition(":")[0] if auth.startswith("Basic ") else None
        with open(LOG, "a") as log:
            log.write((f"connect {user} " if user else "connect direct ") + f"{self.path}\n")
        self.answer(402 if host == "broke.co.uk" else 403)
        self.close_connection = True

    def do_GET(self):
        parts = urlsplit(self.path)
        host = parts.hostname or self.headers.get("Host", "").split(":")[0]
        auth = self.headers.get("Proxy-Authorization", "")
        user = base64.b64decode(auth[6:]).decode().partition(":")[0] if auth.startswith("Basic ") else None
        with open(LOG, "a") as log:
            log.write((f"proxy {user} " if user else "direct ") + f"{host}{parts.path}\n")
        cf = (("Server", "cloudflare"), ("CF-Ray", "1"))
        if host in ("html.duckduckgo.com", "www.google.com"):
            return self.answer(403, CHALLENGE, cf)
        if host == "missing.co.th":
            return self.answer(404, b"<html><body>not here</body></html>")
        if host == "busy.example.net":
            return self.answer(429, b"slow down", (("Retry-After", "30"),))
        if host == "wall.de":
            return self.answer(403, DATADOME, (("X-DataDome", "protected"),))
        if host == "down.example.com":
            return self.answer(503, b"<html><body>Service temporarily unavailable</body></html>", cf)
        if parts.port == 8080 and user:
            return self.answer(403, b"residential proxy: port not allowed",
                               (("X-Residential-Proxy-Error", "Port Not Allowed"),))
        if host == "big.example.com":
            return self.answer(200, b"<html><body><p>" + b"x" * (6 * 1024 * 1024) + b"</p></body></html>")
        if user is None:
            if host == "blocked.co.th":
                return self.answer(403, CHALLENGE, cf)
            if host in ("forbidden.example.com", "broke.co.uk", "fenced.example.com"):
                return self.answer(403, b"<html><body>Forbidden</body></html>")
            return self.answer(200, page("direct"))
        if host == "fenced.example.com":
            return self.answer(403, b"residential proxy: target not allowed",
                               (("X-Residential-Proxy-Error", "Target Not Allowed"),))
        if host == "broke.co.uk":
            return self.answer(402, b"residential proxy: traffic used up",
                               (("X-Residential-Proxy-Error", "Residential Proxy Out Of Service"),))
        return self.answer(200, page(f"via residential {user}"))


ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
