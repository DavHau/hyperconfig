"""fetch.py's render() with the real browser, one seam: the test site on
127.0.0.1 counts as public. Usage: render.py <fetch.py> <browser executable>
<certificate and key>

Asserts: the page's script ran; Linux persona, no webdriver flag, no
WebRTC, canvas readback without noise; the mouse draws a path (humanize);
every request, the browser's own included, went through the guard proxy to
the test site only. Through the residential proxy (a stand-in here) a page
that moves on to a search-result page, by script or redirect, ends as `serp`
and never comes back as content; a script's move sends no request there, and
a host that is all search engine gets no tunnel at all.
"""

import asyncio
import http.server
import importlib.util
import re
import ssl
import sys
import threading
import time

import camoucat.sync_api

PAGE = b"""<!doctype html><title>t</title><body style="height:900px"><p id=o>raw</p><p id=m></p>
<canvas id=c width=80 height=20></canvas><script>
const x = c.getContext('2d'); x.fillStyle = '#123456'; x.fillRect(0, 0, 80, 20);
const d = x.getImageData(0, 0, 80, 20).data; let exact = true;
for (let i = 0; i < d.length; i += 4) exact &&= d[i] == 0x12 && d[i+1] == 0x34 && d[i+2] == 0x56 && d[i+3] == 255;
o.textContent = `UA=${navigator.userAgent} canvas=${exact} webdriver=${navigator.webdriver} rtc=${typeof RTCPeerConnection}`;
let n = 0; addEventListener('mousemove', () => { m.textContent = `moves=${++n}`; });
</script></body>"""

GOOGLE = "https://www.google.com/search?q=x"
SCRIPTS = {"/moves-on": GOOGLE, "/moves-to-hop": "/hop", "/moves-to-duck": "/hop-duck", "/moves-late": "/hop"}
HOPS = {"/hop": GOOGLE, "/hop-duck": "https://duckduckgo.com/?q=x"}

spec = importlib.util.spec_from_file_location("fetch", sys.argv[1])
fetch = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fetch)
fetch.CAMOUCAT = sys.argv[2]


class Site(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path in HOPS:
            self.send_response(302)
            self.send_header("location", HOPS[self.path])
            self.end_headers()
            return
        self.send_response(200)
        for name, value in (("content-type", "text/html"), ("cf-ray", "8f00-SIN"), ("cf-mitigated", "challenge")):
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(f"<!doctype html><p>x</p><script>setTimeout(() => {{ location = '{SCRIPTS[self.path]}' }}, "
                          f"{1500 if self.path == '/moves-late' else 0})</script>".encode()
                         if self.path in SCRIPTS else PAGE)

    def log_message(self, *args):
        pass


site = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Site)
threading.Thread(target=site.serve_forever, daemon=True).start()
asked = []


def public_addr(host, port):
    asked.append((host, port))
    if (host, port) != site.server_address:
        raise fetch.Failure("private_address", f"{host} is not the test site")
    return host


fetch.public_addr = public_addr
read_page, moved = fetch.read_page, []


def read_after_a_move(page):
    if not moved:
        page.mouse.move(50, 50)
        page.mouse.move(500, 400)
        moved.append(True)
    return read_page(page)


fetch.read_page = read_after_a_move
_, status, html = fetch.render(f"http://127.0.0.1:{site.server_port}/", time.monotonic() + 200)
print(status, re.search(r'<p id="o">(.*?)</p>', html).group(1), re.search(r"moves=\d+", html).group(0))
print("asked of the guard proxy:", sorted(set(asked)))
assert status == 200
assert re.search(r"UA=Mozilla/5\.0 \(X11; .*Linux x86_64; .*canvas=true webdriver=false rtc=undefined", html)
assert int(re.search(r"moves=(\d+)", html).group(1)) > 10, "the mouse jumped: humanize is off"
assert set(asked) == {site.server_address}



# ---- through the residential proxy: search-result pages ----
class Search(http.server.BaseHTTPRequestHandler):
    """The search engines, over TLS: they answer, so a request that gets there is seen."""

    def do_GET(self):
        searched.append(self.path)
        self.send_response(200)
        self.send_header("content-type", "text/html")
        self.end_headers()
        self.wfile.write(b"<!doctype html><p>RESULTS</p><script>setInterval(() => fetch('/more'), 1000)</script>")

    def log_message(self, *args):
        pass


class Quiet(http.server.ThreadingHTTPServer):
    def handle_error(self, *args):  # connections opened ahead and dropped
        pass


class AnyCertificate:
    """The browser, accepting the stand-in's certificate."""

    def __init__(self, browser):
        self.browser = browser

    def new_page(self):
        return self.browser.new_page(ignore_https_errors=True)

    def close(self):
        self.browser.close()


searched, tunnels = [], []
search = Quiet(("127.0.0.1", 0), Search)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(sys.argv[3])
search.socket = context.wrap_socket(search.socket, server_side=True, do_handshake_on_connect=False)
threading.Thread(target=search.serve_forever, daemon=True).start()
new_browser = camoucat.sync_api.NewBrowser
camoucat.sync_api.NewBrowser = lambda *args, **kw: AnyCertificate(new_browser(*args, **kw))


async def residential_connect(self, host, port):
    tunnels.append(host)
    return await asyncio.open_connection("127.0.0.1", site.server_port if host == "127.0.0.1" else search.server_port)


fetch.public_addr = lambda host, port: host
fetch.GuardProxy.residential_connect = residential_connect
fetch.RESIDENTIAL = ("127.0.0.1", 1, "th")
# The stand-in does answer: a page that is no result page loads through it.
assert "RESULTS" in fetch.render("https://www.google.com/about", time.monotonic() + 60)[2] and searched
for path in ("/moves-on", "/hop", "/moves-to-hop", "/hop-duck", "/moves-to-duck", "/moves-late"):
    searched.clear()
    tunnels.clear()
    try:
        got = fetch.render(f"http://127.0.0.1:{site.server_port}{path}", time.monotonic() + 60)
        raise AssertionError(f"{path}: a search-result page came back: {got}")
    except fetch.Failure as exc:
        print(path, exc.kind, fetch.CURRENT, "requests:", searched, "tunnels:", tunnels)
        assert len(searched) <= 1, "the search page went on loading"
        assert exc.kind == "serp" and fetch.is_serp(fetch.CURRENT)
    if path == "/moves-on":
        assert not [p for p in searched if p.startswith("/search")], searched
    if "duck" in path:
        assert not searched and "duckduckgo.com" not in tunnels, (searched, tunnels)
