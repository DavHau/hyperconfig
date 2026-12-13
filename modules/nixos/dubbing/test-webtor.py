# A stand-in for Webtor's API in ./test.nix: GET
# /api/v1/resource/<hash>/export/<content>?output=download with the agents'
# Bearer key answers the export shape; the link serves the test video
# (Range supported) under /torrent-http-proxy/.
import http.server
import json
import os
import sys

port, key, video = int(sys.argv[1]), open(sys.argv[2]).read().strip(), sys.argv[3]


class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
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
            start = 0
            rng = self.headers.get("Range")
            if rng and rng.startswith("bytes="):
                start = int(rng[6:].split("-")[0])
                self.send_response(206)
            else:
                self.send_response(200)
            self.send_header("Content-Length", str(len(data) - start))
            self.end_headers()
            self.wfile.write(data[start:])
            return
        self.send_response(404)
        self.end_headers()


http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
