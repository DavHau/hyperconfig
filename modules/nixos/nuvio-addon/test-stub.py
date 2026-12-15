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
JWT = "eyJhbGciOiJIUzI1NiJ9.eyJoYXNoIjoiYWIifQ.c2ln"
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
    do_PROPFIND = do_GET
    do_OPTIONS = do_GET

    def do_PUT(self):
        with open("/run/stub-requests", "a") as f:
            f.write(f"WRITE {self.name} {self.command} {self.path}\n")
        return self.send(403, "no")

    do_DELETE = do_MKCOL = do_MOVE = do_COPY = do_PROPPATCH = do_POST = do_LOCK = do_PUT


def dav_entry(href, size=None):
    rt = "<resourcetype/>" if size is not None else "<resourcetype><collection/></resourcetype>"
    extra = f"<getcontentlength>{size}</getcontentlength><getcontenttype>video/x-matroska</getcontenttype>" if size is not None else ""
    return (f"<response><href>{href}</href><propstat><prop>{rt}{extra}"
            "<getlastmodified>Tue, 15 Dec 2026 10:00:00 GMT</getlastmodified></prop>"
            "<status>HTTP/1.1 200 OK</status></propstat></response>")


class Webtor(H):
    name = "webtor"

    def dav(self, r):
        """Webtor's read-only vault tree (../webtor/web-ui-webdav-vault.patch)."""
        with open("/run/stub-dav", "a") as f:
            f.write(f"{self.command} {r} range={self.headers.get('Range')} auth={self.headers.get('Authorization')}\n")
        dom = "https://webtor.example"
        ms = lambda *e: '<?xml version="1.0" encoding="UTF-8"?><multistatus xmlns="DAV:">' + "".join(e) + "</multistatus>"
        xml = "application/xml; charset=utf-8"
        if self.command == "OPTIONS":
            return self.send(200, "", "text/plain", {"DAV": "1", "Allow": "OPTIONS, GET, HEAD, PROPFIND"})
        if self.command == "PROPFIND" and r == "/":
            return self.send(207, ms(dav_entry("/webdav/"), dav_entry("/webdav/Some%20Film/")), xml)
        if self.command == "PROPFIND" and r == "/Some%20Film/":
            return self.send(207, ms(dav_entry("/webdav/Some%20Film/"), dav_entry("/webdav/Some%20Film/film.mkv", len(FILE))), xml)
        if self.command == "PROPFIND" and r == "/Some%20Film/film.mkv":
            return self.send(207, ms(dav_entry("/webdav/Some%20Film/film.mkv", len(FILE))), xml)
        if self.command in ("GET", "HEAD") and r == "/Some%20Film/film.mkv":
            return self.send(307, "", "text/plain", {"Location": f"{dom}/torrent-http-proxy/ab12/Some%20Film/film.mkv?api-key={FILE_KEY}&download=true&token={FILE_TOKEN}"})
        if self.command in ("GET", "HEAD") and r == "/Some%20Film/evil.mkv":
            return self.send(307, "", "text/plain", {"Location": "https://evil.example/torrent-http-proxy/x"})
        if self.command in ("GET", "HEAD") and r == "/Some%20Film/up.mkv":
            return self.send(307, "", "text/plain", {"Location": f"{dom}/torrent-http-proxy/../token/{tok('webtor-webdav')}/x"})
        # Webtor's error pages echo the request URI, token included
        return self.send(404, f"<html>not found: {self.path}</html>", "text/html")

    def route(self):
        t = tok("webtor-stremio")
        p = self.path
        dpre = f"/token/{tok('webtor-webdav')}/webdav/vault"
        if p.startswith(dpre + "/"):
            return self.dav(p[len(dpre):])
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
        if r == "stream/movie/tt0000001.json":
            return self.send(200, {"streams": [
                {"name": "Webtor vault", "title": "Some Film (vault)", "url": f"{dom}/token/{t}/stremio/resolve/{JWT}"},
                {"name": "[WT] bitmagnet 1080p", "title": "Some.Film.1080p", "url": f"{dom}/token/{t}/stremio/resolve/{JWT}x"},
                {"name": "leak", "title": f"x {t}", "url": f"{dom}/token/{t}/stremio/resolve/{JWT}y"},
                {"name": "p2p", "infoHash": "ab" * 20},
            ]})
        if r.startswith(f"resolve/{JWT}"):
            return self.send(302, "", "text/plain", {"Location": f"{dom}/torrent-http-proxy/ab12/Some%20Film/film.mkv?api-key={FILE_KEY}&download=true&token={FILE_TOKEN}"})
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
            return self.send(200, {"meta": {"id": "tt0000001", "type": "movie", "name": "Some Film"}})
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
