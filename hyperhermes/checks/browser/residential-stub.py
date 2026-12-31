"""Stand-in residential proxy and page for the browser check (default.nix).

On 127.0.0.1:<port> it is both:
  - an HTTP proxy: a request in absolute-URI form (http://...) without
    Proxy-Authorization gets 407 with a Basic challenge, as the real gateway
    answers; with it, the page `via residential <username>`;
  - the page itself for direct requests (origin-form): `direct`.
So the page text says whether the browser went through the proxy and with
which proxy username (the country, and the sticky exit session). Every page
also names its own path and links to `<path>-next`, so a click on that link
proves which page a ref belonged to (concurrency.py).

A path starting with /blocked fetched directly is a Cloudflare-style block
page instead (403, title "Attention Required! | Cloudflare", "Performing
security verification"): the site refuses this host's IP and serves the real
page only through the proxy (residential.py's automatic switch).

Sites that do not answer this host, for direct connections: <port>+1 accepts
and never answers (the TLS hello, or a plain request: a site that connects
and is slow), <port>+2 accepts no connection (its backlog is full). Through
the proxy http pages of theirs load like any other; a CONNECT (https) is
logged as `connect <username> <host:port>` and refused with 502.
"""
import base64
import html
import socket
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit


class H(BaseHTTPRequestHandler):
    def do_CONNECT(self):
        auth = self.headers.get("Proxy-Authorization", "")
        user = base64.b64decode(auth[6:]).decode().partition(":")[0]
        print(f"connect {user} {self.path}", flush=True)
        self.send_error(502)

    def do_GET(self):
        if self.path.startswith("http://"):
            auth = self.headers.get("Proxy-Authorization", "")
            if not auth.startswith("Basic "):
                self.send_response(407)
                self.send_header("Proxy-Authenticate", 'Basic realm="residential"')
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            user = base64.b64decode(auth[6:]).decode().partition(":")[0]
            text = f"via residential {user}"
            path = urlsplit(self.path).path
        else:
            text = "direct"
            path = urlsplit(self.path).path
        p = html.escape(path)
        if text == "direct" and path.startswith("/blocked"):
            body = (b"<html><head><title>Attention Required! | Cloudflare</title></head><body>"
                    b"<h1>Performing security verification</h1><p>This website uses a security service "
                    b"to protect against malicious bots.</p></body></html>")
            self.send_response(403)
            self.send_header("Content-Type", "text/html")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        body = (f"<html><body><p>{text}</p><p>page {p}</p>"
                f"<a href=\"{p}-next\">next {p}</a></body></html>").encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *a):
        pass


def mute(server, kept):
    while True:
        kept.append(server.accept()[0])


PORT = int(sys.argv[1])
threading.Thread(target=mute, args=(socket.create_server(("127.0.0.1", PORT + 1)), []), daemon=True).start()
full = socket.create_server(("127.0.0.1", PORT + 2), backlog=0)
waiting = [socket.socket() for _ in range(4)]
for s in waiting:
    s.setblocking(False)
    s.connect_ex(("127.0.0.1", PORT + 2))

ThreadingHTTPServer(("127.0.0.1", PORT), H).serve_forever()
