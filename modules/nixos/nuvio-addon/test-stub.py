"""Stub backends for ./test.nix, in one process:
  127.0.0.1:3341  Webtor (add-on routes under /token/<webtor token>/stremio/,
                  /resolve -> 302 to a /torrent-http-proxy/ link with its
                  own api-key and token, the file itself with Range)
  127.0.0.1:3347  subtitle-ai (/token/<subs token>/subtitles|sub/...; the
                  base of its URLs from X-Subtitle-AI-Base, as the real one)
  /run/dubd/ui.sock  dubd (/dub/addon/<dub token>/stream|hls/...)
  127.0.0.1:3380  the internet: /cinemeta/... and /os/... (OpenSubtitles v3)
A backend answers 500 while /run/stub-down/<name> exists (webtor, subs,
dub, cinemeta, os). Every request path is appended to /run/stub-requests.
"""

import http.server
import json
import os
import re
import socketserver
import sys
import threading

VARS = "/run/test-vars"
FILE = bytes(range(256)) * 4096  # 1 MiB
FILE_KEY = "fffffff0-0000-4000-8000-000000000001"
FILE_TOKEN = "eyJfile.eyJtoken.sig"


def _jwt(claims):
    import base64

    def enc(o):
        return base64.urlsafe_b64encode(json.dumps(o).encode()).rstrip(b"=").decode()

    return f"{enc({'alg': 'HS256'})}.{enc(claims)}.c2ln"


# Webtor's resolve tokens name the torrent (hash) and the file (idx) or the
# episode (s, e); the Local torrent add-on reads them
HASH_V, HASH_B, HASH_P, HASH_E = "ab" * 20, "cd" * 20, "ef" * 20, "12" * 20
JWT = _jwt({"hash": HASH_V, "idx": 0})
JWT_B = _jwt({"hash": HASH_B})
JWT_PACK = _jwt({"hash": HASH_P, "s": 1, "e": 2})
JWT_EP = _jwt({"hash": HASH_E, "s": 1, "e": 2})
# a result Webtor could not resolve to an infohash (a .torrent-only link)
JWT_NOHASH = _jwt({"s": 1, "e": 2})
JWTS = (JWT, JWT_B, JWT_PACK, JWT_EP, JWT_NOHASH)
JOB = "0123456789abcdef0123456789abcdef"


def tok(gen):
    with open(f"{VARS}/{gen}/{'key' if gen == 'nuvio-addon-key' else 'token'}") as f:
        return f.read().strip()


def down(name):
    return os.path.exists(f"/run/stub-down/{name}")


class H(http.server.BaseHTTPRequestHandler):
    name = "?"

    def log_message(self, *a):
        pass

    def address_string(self):
        return "stub"

    def send(self, code, body=b"", ctype="application/json", extra=None):
        if isinstance(body, (dict, list)):
            body = json.dumps(body).encode()
        elif isinstance(body, str):
            body = body.encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def do_GET(self):
        with open("/run/stub-requests", "a") as f:
            f.write(f"{self.name} {self.path}\n")
        if down(self.name):
            return self.send(500, "down")
        return self.route()

    do_HEAD = do_GET


class Webtor(H):
    name = "webtor"

    def route(self):
        t = tok("webtor-stremio")
        p = self.path
        pre = f"/token/{t}/stremio/"
        if p.startswith("/torrent-http-proxy/"):
            path, _, q = p.partition("?")
            if path != "/torrent-http-proxy/ab12/Some%20Film/film.mkv" or q != f"api-key={FILE_KEY}&download=true&token={FILE_TOKEN}":
                return self.send(403, "bad link")
            rng = self.headers.get("Range")
            m = re.fullmatch(r"bytes=(\d+)-(\d*)", rng or "")
            if m:
                a = int(m.group(1))
                b = int(m.group(2)) if m.group(2) else len(FILE) - 1
                return self.send(206, FILE[a : b + 1], "video/x-matroska", {"Content-Range": f"bytes {a}-{b}/{len(FILE)}", "Accept-Ranges": "bytes"})
            return self.send(200, FILE, "video/x-matroska", {"Accept-Ranges": "bytes"})
        if not p.startswith(pre):
            return self.send(404, "no")
        r = p[len(pre):]
        dom = "https://webtor.example"
        # tt0000002: the same streams, Cinemeta knows no runtime for it
        if r in ("stream/movie/tt0000001.json", "stream/movie/tt0000002.json"):
            return self.send(200, {"streams": [
                {"name": "⭐ [⚡WT]\nVault\n2160p DV HDR Remux", "title": "Some.Film.2160p.REMUX\n💾 64.29 GB ⚙️ Vault", "url": f"{dom}/token/{t}/stremio/resolve/{JWT}", "behaviorHints": {"bingeGroup": "webtorio|x", "videoSize": 69030000000}},
                {"name": "[WT]\nbitmagnet\n1080p", "title": "Some.Film.1080p\n👤 12 💾 7.40 GB", "url": f"{dom}/token/{t}/stremio/resolve/{JWT_B}"},
                {"name": "leak", "title": f"x {t}", "url": f"{dom}/token/{t}/stremio/resolve/{JWT_PACK}"},
                {"name": "p2p", "infoHash": "ab" * 20},
            ]})
        if r == "stream/series/tt0000003:1:2.json":
            return self.send(200, {"streams": [
                {"name": "[WT]\nbitmagnet\n1080p", "title": "Show.S01.1080p\n💾 30 GB", "url": f"{dom}/token/{t}/stremio/resolve/{JWT_PACK}"},
                {"name": "[WT]\nThe Pirate Bay\n1080p", "title": "Show.S01E02.1080p\n👤 5 💾 2 GB", "url": f"{dom}/token/{t}/stremio/resolve/{JWT_EP}"},
                {"name": "[WT]\nYTS\n1080p", "title": "Show.S01E02.REPACK.1080p", "url": f"{dom}/token/{t}/stremio/resolve/{JWT_NOHASH}"},
            ]})
        if r == "vault/files.json":
            # what ./test.nix put there, {T} for the token
            with open("/run/stub-vault") as f:
                return self.send(200, f.read().replace("{T}", t).replace("{J}", JWT))
        if r.startswith("resolve/") and r[len("resolve/"):] in JWTS:
            return self.send(302, "", "text/plain", {"Location": f"{dom}/torrent-http-proxy/ab12/Some%20Film/film.mkv?api-key={FILE_KEY}&download=true&token={FILE_TOKEN}"})
        if r.startswith("catalog/series/webtor-vault"):
            return self.send(200, {"metas": []})
        if r.startswith("catalog/movie/webtor-vault"):
            return self.send(200, {"metas": [{"id": "tt0000001", "type": "movie", "name": "Some Film", "poster": "https://img.example/p.jpg"}]})
        if r.startswith("meta/movie/wtv:"):
            return self.send(200, {"meta": {"id": r[len("meta/movie/"):-5], "type": "movie", "name": "Vault only"}})
        return self.send(404, "no")


class Subs(H):
    name = "subs"

    def route(self):
        t = tok("subtitle-ai-addon")
        base = self.headers.get("X-Subtitle-AI-Base", "http://127.0.0.1:3347")
        p = self.path
        if p.startswith(f"/token/{t}/subtitles/movie/tt0000001"):
            return self.send(200, {"subtitles": [
                {"id": "ai-tha", "url": f"{base}/token/{t}/sub/{JOB}.tha.srt", "lang": "tha", "label": "Thai (AI)"},
                {"id": "ai-eng", "url": f"{base}/token/{t}/sub/{JOB}.eng.srt", "lang": "eng", "label": "English (OpenSubtitles)"},
            ], "cacheMaxAge": 0})
        if p == f"/token/{t}/sub/{JOB}.tha.srt":
            return self.send(200, "1\n00:00:01,000 --> 00:00:02,000\nสวัสดี\n", "application/x-subrip")
        return self.send(404, "no")


class Dub(H):
    name = "dub"

    def route(self):
        t = tok("dubbing-addon")
        base = f"https://webtor.example/dub/addon/{t}/hls/7/dub-only"
        p = self.path
        pre = f"/dub/addon/{t}/"
        if not p.startswith(pre):
            return self.send(404, "not found\n", "text/plain")
        r = p[len(pre):]
        if r == "stream/movie/tt0000001.json":
            return self.send(200, {"streams": [{"name": "Thai dub (AI)", "title": "Thai dub (AI)", "url": f"{base}/master.m3u8"}]})
        m3u8 = "application/vnd.apple.mpegurl"
        if r == "hls/7/dub-only/master.m3u8":
            return self.send(200, f'#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="Thai",URI="{base}/dub.m3u8"\n#EXT-X-STREAM-INF:BANDWIDTH=1,AUDIO="aud"\n{base}/video.m3u8\n', m3u8)
        if r == "hls/7/dub-only/video.m3u8":
            return self.send(200, f'#EXTM3U\n#EXT-X-MAP:URI="{base}/video/init.mp4"\n#EXTINF:6.0,\n{base}/video/v-1.m4s\n#EXT-X-ENDLIST\n', m3u8)
        if r == "hls/7/dub-only/video/v-1.m4s":
            return self.send(200, b"SEGMENT" * 100, "video/mp4")
        return self.send(404, "not found\n", "text/plain")


class Internet(H):
    name = "internet"

    def do_GET(self):
        n = "cinemeta" if self.path.startswith("/cinemeta/") else "os"
        with open("/run/stub-requests", "a") as f:
            f.write(f"{n} {self.path}\n")
        if down(n):
            return self.send(500, "down")
        p = self.path
        # Cinemeta's catalogs answer 307 elsewhere (cinemeta-catalogs.strem.io);
        # here: one redirect on the same origin is served, the others refused
        redirects = {
            "/cinemeta/catalog/movie/year/genre=Drama.json": "/cinemeta-catalogs/year/catalog/movie/year/genre=Drama.json",
            "/cinemeta/catalog/movie/year/genre=Loopback.json": "http://127.0.0.1:3341/stub-ssrf/loopback",
            "/cinemeta/catalog/movie/year/genre=Literal.json": "https://127.0.0.1:3341/stub-ssrf/literal",
            "/cinemeta/catalog/movie/year/genre=Foreign.json": "https://cinemeta.evil.example/stub-ssrf/foreign",
            "/cinemeta/catalog/movie/year/genre=Private.json": "https://cinemeta-catalogs.private.example/stub-ssrf/private",
            "/cinemeta/catalog/movie/year/genre=Plain.json": "http://cinemeta-catalogs.private.example/stub-ssrf/plain",
            "/cinemeta/catalog/movie/year/genre=Loop.json": "/cinemeta/catalog/movie/year/genre=Loop.json",
        }
        if p in redirects:
            return self.send(307, "", "text/plain", {"Location": redirects[p]})
        if p == "/cinemeta-catalogs/year/catalog/movie/year/genre=Drama.json":
            return self.send(200, {"metas": [{"id": "tt0000002", "type": "movie", "name": "Redirected Film"}]})
        if p == "/cinemeta/manifest.json":
            return self.send(200, {"catalogs": [
                {"type": "movie", "id": "top", "name": "Popular", "extra": [{"name": "genre"}, {"name": "search"}, {"name": "skip"}]},
                {"type": "series", "id": "top", "name": "Popular", "extra": [{"name": "search"}, {"name": "skip"}]},
                {"type": "movie", "id": "year", "name": "New", "extra": [{"name": "genre", "isRequired": True}]},
                {"type": "series", "id": "calendar-videos", "name": "Calendar"},
            ]})
        if p.startswith("/cinemeta/catalog/movie/top"):
            return self.send(200, {"metas": [{"id": "tt0000001", "type": "movie", "name": "Some Film"}]})
        if p == "/cinemeta/meta/movie/tt0000001.json":
            return self.send(200, {"meta": {"id": "tt0000001", "type": "movie", "name": "Some Film", "runtime": "166 min"}})
        if p == "/cinemeta/meta/series/tt0000004.json":
            return self.send(200, {"meta": {"id": "tt0000004", "type": "series", "name": "Some Show", "description": "About a show.", "videos": [
                {"season": 1, "episode": n, "name": f"Chapter {n}", "overview": "What happens.", "released": "2014-03-09T00:00:00Z"} for n in (1, 2, 3)]}})
        if p.startswith("/os/subtitles/movie/tt0000001"):
            return self.send(200, {"subtitles": [
                {"id": "1", "url": "https://dl.opensubtitles.example/ger.srt", "lang": "ger"},
                {"id": "2", "url": "https://dl.opensubtitles.example/eng.srt", "lang": "eng"},
            ]})
        return self.send(404, "no")


class TS(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True


class US(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True

    def get_request(self):
        r, _ = super().get_request()
        return r, ("unix", 0)


def main():
    os.makedirs("/run/stub-down", exist_ok=True)
    servers = [TS(("127.0.0.1", 3341), Webtor), TS(("127.0.0.1", 3347), Subs), TS(("127.0.0.1", 3380), Internet)]
    os.makedirs("/run/dubd", exist_ok=True)
    if os.path.exists("/run/dubd/ui.sock"):
        os.unlink("/run/dubd/ui.sock")
    u = US("/run/dubd/ui.sock", Dub)
    os.chmod("/run/dubd/ui.sock", 0o666)
    servers.append(u)
    for s in servers[1:]:
        threading.Thread(target=s.serve_forever, daemon=True).start()
    servers[0].serve_forever()


if __name__ == "__main__":
    sys.exit(main())
