# A stand-in for Webtor's API in ./test.nix: GET
# /api/v1/resource/<hash>/export/<content>?output=download with the agents'
# Bearer key answers the export shape; the link serves the test video
# (Range supported) under /torrent-http-proxy/. Also stands in for the
# video-id lookups (dubbing/resolve.py): Cinemeta's search
# (/catalog/<type>/top/search=<q>.json, one series) and bitmagnet's
# GraphQL (POST /graphql: knows no torrent; the requests are logged).
import http.server
import urllib.parse
import json
import os
import sys

port, key, video = int(sys.argv[1]), open(sys.argv[2]).read().strip(), sys.argv[3]


def send_json(h, obj):
    body = json.dumps(obj).encode()
    h.send_response(200)
    h.send_header("Content-Type", "application/json")
    h.send_header("Content-Length", str(len(body)))
    h.end_headers()
    h.wfile.write(body)


class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        if self.path == "/graphql":
            q = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)))
            print("bitmagnet asked for", q.get("variables"), flush=True)
            return send_json(self, {"data": {"torrentContent": {"search": {"items": []}}}})
        self.send_response(404)
        self.end_headers()

    def do_GET(self):
        if self.path.startswith("/catalog/series/top/search="):
            query = urllib.parse.unquote(self.path.split("search=", 1)[1].removesuffix(".json"))
            print("cinemeta asked for", query, flush=True)
            metas = [{"id": "tt2297757", "imdb_id": "tt2297757", "type": "series", "name": "Nathan for You",
                      "releaseInfo": "2013-2017"}] if query.lower() == "nathan for you" else []
            return send_json(self, {"metas": metas})
        if self.path.startswith("/catalog/"):
            return send_json(self, {"metas": []})
        if self.path.startswith("/api/v1/resource/"):
            if self.headers.get("Authorization") != "Bearer " + key:
                self.send_response(401)
                self.end_headers()
                return
            body = json.dumps({"source": {"name": "Test Film (2026).mkv", "size": os.path.getsize(video)},
                               "exports": {"download": {"url": "https://webtor.example/torrent-http-proxy/abc/Test%20Film.mkv?token=x"}}}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if self.path.startswith("/torrent-http-proxy/abc/"):
            data = open(video, "rb").read()
            start, end = 0, len(data) - 1
            rng = self.headers.get("Range")
            if rng and rng.startswith("bytes="):
                a, _, b = rng[6:].partition("-")
                start, end = int(a), min(end, int(b)) if b else end
                self.send_response(206)
                self.send_header("Content-Range", f"bytes {start}-{end}/{len(data)}")
            else:
                self.send_response(200)
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("Content-Length", str(end + 1 - start))
            self.end_headers()
            try:
                self.wfile.write(data[start:end + 1])
            except (BrokenPipeError, ConnectionResetError):   # ffmpeg seeks away
                pass
            return
        self.send_response(404)
        self.end_headers()


http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
