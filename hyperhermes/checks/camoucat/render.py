"""fetch.py's render() with the real browser, one seam: the test site on
127.0.0.1 counts as public. Usage: render.py <fetch.py> <browser executable>

Asserts: the page's script ran; Linux persona, no webdriver flag, no
WebRTC, canvas readback without noise; the mouse draws a path (humanize);
every request, the browser's own included, went through the guard proxy to
the test site only.
"""

import http.server
import importlib.util
import re
import sys
import threading
import time

PAGE = b"""<!doctype html><title>t</title><body style="height:900px"><p id=o>raw</p><p id=m></p>
<canvas id=c width=80 height=20></canvas><script>
const x = c.getContext('2d'); x.fillStyle = '#123456'; x.fillRect(0, 0, 80, 20);
const d = x.getImageData(0, 0, 80, 20).data; let exact = true;
for (let i = 0; i < d.length; i += 4) exact &&= d[i] == 0x12 && d[i+1] == 0x34 && d[i+2] == 0x56 && d[i+3] == 255;
o.textContent = `UA=${navigator.userAgent} canvas=${exact} webdriver=${navigator.webdriver} rtc=${typeof RTCPeerConnection}`;
let n = 0; addEventListener('mousemove', () => { m.textContent = `moves=${++n}`; });
</script></body>"""

spec = importlib.util.spec_from_file_location("fetch", sys.argv[1])
fetch = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fetch)
fetch.CAMOUCAT = sys.argv[2]


class Site(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        for name, value in (("content-type", "text/html"), ("cf-ray", "8f00-SIN"), ("cf-mitigated", "challenge")):
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(PAGE)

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
