"""Stand-in for the sites and the residential proxy of the web-extract check.

One HTTP server on 127.0.0.1:<port> (argv[1]); every request comes in
absolute-URI form (http://<host>/<path>) or, through the residential
proxy, inside a CONNECT tunnel, because the check's worker shim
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
                    the real gateway does (X-Residential-Proxy-Error);
  big.example.com   a 6 MB page (over the proxy's 5 MB cap);
  down.example.com  503 behind Cloudflare (Server, CF-Ray), plain body: the
                    origin is down, not a block (no proxy retry);
  fenced.example.com direct 403; the proxy refuses it itself (403 with
                    X-Residential-Proxy-Error, as the gateway's "Target Not
                    Allowed"), as it does any plain-http URL on port 8080;
  https through the proxy: 402 for broke.co.uk, TLS for mute*, else 403
                    (the gateway's refusal of a tunnel);
  mute*.co.th, unreachable*: do not answer the direct fetch (./shim.py dials
                    port+1, which accepts and never answers the TLS hello,
                    or port+2, whose full backlog accepts nothing); through
                    the proxy a page, over TLS too (certificate: argv[3]),
                    but unreachable-dead.co.th 502, mute-gone.co.th 404,
                    mute-big.co.th 6 MB, unreachable-zip.co.th a zip file,
                    unreachable-serp.co.th a redirect to Google's results,
                    and *-hang.co.th no answer to the CONNECT at all;
  back.co.th        a page directly, 502 from the proxy;
  toserp.example.com redirects to Google's results;
  slow.co.th        answers directly at once and sends its page over 14 s
                    (port+3);
  moved.example.com redirects to https://mute-moved.co.th/;
  html.duckduckgo.com, www.google.com: a challenge both ways (a search
                    engine; the plugin must never send it to the proxy).
"""
import base64
import socket
import ssl
import sys
import threading
import time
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


def refusal(host, port):
    """The residential proxy's own refusal, in a CONNECT or an absolute-URI request alike, as the gateway's."""
    if port == "8080":
        return 403, "Port Not Allowed"
    return {"broke.co.uk": (402, "Residential Proxy Out Of Service"),
            "fenced.example.com": (403, "Target Not Allowed"),
            "back.co.th": (502, "Residential Proxy Refused"),
            "unreachable-dead.co.th": (502, "Residential Proxy Refused")}.get(host)


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"

    def log_message(self, *a):
        pass

    def answer(self, status, body=b"", headers=()):
        self.send_response(status)
        if "Content-Type" not in dict(headers):
            self.send_header("Content-Type", "text/html; charset=utf-8")
        for k, v in headers:
            self.send_header(k, v)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    tunnel = None  # (username, host) once a CONNECT for plain http was accepted

    def do_CONNECT(self):
        host, port = self.path.rsplit(":", 1)
        auth = self.headers.get("Proxy-Authorization", "")
        user = base64.b64decode(auth[6:]).decode().partition(":")[0] if auth.startswith("Basic ") else None
        refused = refusal(host, port)
        hang = host.endswith("-hang.co.th")
        if port == "443" or refused or hang:
            with open(LOG, "a") as log:
                log.write((f"connect {user} " if user else "connect direct ") + f"{self.path}\n")
        if hang:
            time.sleep(45)  # the real gateway waits 40 s for its provider
            return
        if port != "443" and not refused:
            self.send_response(200)
            self.end_headers()
            self.tunnel, self.close_connection = (user, host), False
            return
        if user and host.startswith("mute"):
            self.send_response(200)
            self.end_headers()
            self.wfile.flush()
            with TLS.wrap_socket(self.connection, server_side=True) as tls:
                path = tls.recv(65536).split(b" ")[1].decode()
                with open(LOG, "a") as log:
                    log.write(f"proxy {user} {host}{path}\n")
                status, body = "200 OK", page(f"via residential {user}")
                if host == "mute-gone.co.th":
                    status = "404 Not Found"
                if host == "mute-big.co.th":
                    body = b"x" * (6 * 1024 * 1024)
                try:
                    tls.sendall(f"HTTP/1.1 {status}\r\nContent-Type: text/html\r\nContent-Length: {len(body)}\r\n"
                                "Connection: close\r\n\r\n".encode() + body)
                except OSError:  # the client stopped at its size limit
                    pass
            self.close_connection = True
            return
        status, why = refused or (403, "Target Not Allowed")
        self.answer(status, b"residential proxy: refused", (("X-Residential-Proxy-Error", why),))
        self.close_connection = True

    def do_GET(self):
        parts = urlsplit(self.path)
        host = parts.hostname or self.headers.get("Host", "").split(":")[0]
        auth = self.headers.get("Proxy-Authorization", "")
        user = base64.b64decode(auth[6:]).decode().partition(":")[0] if auth.startswith("Basic ") else None
        if self.tunnel:
            user, host = self.tunnel
        with open(LOG, "a") as log:
            log.write((f"proxy {user} " if user else "direct ") + f"{host}{parts.path}\n")
        refused = refusal(host, str(parts.port)) if user and not self.tunnel else None
        if refused:
            return self.answer(refused[0], b"residential proxy: refused", (("X-Residential-Proxy-Error", refused[1]),))
        cf = (("Server", "cloudflare"), ("CF-Ray", "1"))
        if host in ("html.duckduckgo.com", "www.google.com"):
            return self.answer(403, CHALLENGE, cf)
        if host == "moved.example.com" and user is None:
            return self.answer(302, b"", (("Location", "https://mute-moved.co.th/"),))
        if host in ("toserp.example.com", "unreachable-serp.co.th"):
            return self.answer(302, b"", (("Location", "http://www.google.com/search?q=x"),))
        if host == "unreachable-zip.co.th":
            return self.answer(200, b"PK", (("Content-Type", "application/zip"),))
        if host == "missing.co.th":
            return self.answer(404, b"<html><body>not here</body></html>")
        if host == "busy.example.net":
            return self.answer(429, b"slow down", (("Retry-After", "30"),))
        if host == "wall.de":
            return self.answer(403, DATADOME, (("X-DataDome", "protected"),))
        if host == "down.example.com":
            return self.answer(503, b"<html><body>Service temporarily unavailable</body></html>", cf)
        if host == "big.example.com":
            return self.answer(200, b"<html><body><p>" + b"x" * (6 * 1024 * 1024) + b"</p></body></html>")
        if user is None:
            if host == "blocked.co.th":
                return self.answer(403, CHALLENGE, cf)
            if host in ("forbidden.example.com", "broke.co.uk", "fenced.example.com"):
                return self.answer(403, b"<html><body>Forbidden</body></html>")
            return self.answer(200, page("direct"))
        return self.answer(200, page(f"via residential {user}"))


def serve(offset, handle):
    listener = socket.create_server(("127.0.0.1", int(sys.argv[1]) + offset))

    def loop():
        while True:
            threading.Thread(target=handle, args=(listener.accept()[0],), daemon=True).start()

    threading.Thread(target=loop, daemon=True).start()


def mute(conn):
    time.sleep(60)
    conn.close()


def slow(conn):
    conn.recv(65536)
    body = page("slow")
    conn.sendall(f"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: {len(body)}\r\n\r\n".encode())
    time.sleep(14)  # longer than the connect limit
    conn.sendall(body)
    conn.close()


TLS = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
TLS.load_cert_chain(sys.argv[3])
serve(1, mute)
serve(3, slow)
# Accepts nothing: its backlog is full, so the kernel drops further SYNs.
full = socket.socket()
full.bind(("127.0.0.1", int(sys.argv[1]) + 2))
full.listen(0)
filler = [socket.socket() for _ in range(4)]
for f in filler:
    f.setblocking(False)
    f.connect_ex(full.getsockname())

ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
