# Stubs for the lan-front container tests (../bitmagnet/test.nix,
# ../tribler/test.nix): a backend on 127.0.0.1:<backendPort> answering
# 200 "upstream <method> <path> cookie=<Cookie header> key=<X-Api-Key>",
# and an oauth2-proxy stand-in on a unix socket: /oauth2/auth is 202 for
# the cookie `_stub_session=ok` (plus `_stub_user=<name>`: that account
# in X-Auth-Request-Preferred-Username), else 401; /oauth2/start is a 302 to a
# fake issuer. `public` gives vhosts.nix's `public` argument for it, on a
# plain-HTTP port (som's is TLS). `services { pages = { "<path>" = <file>; }; }`
# makes the backend answer those exact paths with the file as text/html
# (application/json for a file ending in .json).
{ pkgs }:
let
  socket = "/run/stub-oauth2/sock";
  backend = pkgs.writeText "stub-backend.py" ''
    import http.server, json, sys
    pages = json.loads(sys.argv[2]) if len(sys.argv) > 2 else {}
    class H(http.server.BaseHTTPRequestHandler):
        def answer(self):
            n = int(self.headers.get("Content-Length") or 0)
            if n:
                self.rfile.read(n)
            if self.path in pages:
                body = open(pages[self.path], "rb").read()
                self.send_response(200)
                self.send_header("Content-Type", "application/json; charset=utf-8" if pages[self.path].endswith(".json") else "text/html; charset=utf-8")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            body = (f"upstream {self.command} {self.path} "
                    f"cookie={self.headers.get('Cookie')} key={self.headers.get('X-Api-Key')}\n").encode()
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        do_GET = do_POST = do_HEAD = do_PUT = do_PATCH = do_DELETE = answer
    http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
  '';
  oauth2 = pkgs.writeText "stub-oauth2.py" ''
    import http.server, os, socketserver
    class H(http.server.BaseHTTPRequestHandler):
        def address_string(self):
            return "unix"
        def do_GET(self):
            if self.path.startswith("/oauth2/auth"):
                cookie = self.headers.get("Cookie") or ""
                ok = "_stub_session=ok" in cookie
                self.send_response(202 if ok else 401)
                # `_stub_user=<name>` next to it: the account name, as
                # lan-front's oauth2-proxy (set-xauthrequest) sends it
                user = [c.split("=", 1)[1] for c in cookie.replace(" ", "").split(";") if c.startswith("_stub_user=")]
                if ok and user:
                    self.send_header("X-Auth-Request-Preferred-Username", user[0])
            elif self.path.startswith("/oauth2/start"):
                self.send_response(302)
                self.send_header("Location", "https://id.example/authorize?client_id=lan-front")
            else:
                self.send_response(404)
            self.send_header("Content-Length", "0")
            self.end_headers()
    class S(socketserver.UnixStreamServer):
        def get_request(self):
            req, _ = super().get_request()
            return req, ("unix", 0)
    path = "${socket}"
    if os.path.exists(path):
        os.unlink(path)
    s = S(path, H)
    os.chmod(path, 0o666)
    s.serve_forever()
  '';
in
{
  public =
    { host, port }:
    {
      inherit host;
      virtualHost.listen = [
        {
          addr = "0.0.0.0";
          inherit port;
        }
      ];
      authAddress = "unix:${socket}:";
    };

  services =
    {
      backendPort,
      pages ? { },
    }:
    {
      stub = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 ${backend} ${toString backendPort} ${pkgs.lib.escapeShellArg (builtins.toJSON pages)}";
      };
      stub-oauth2 = {
        wantedBy = [ "multi-user.target" ];
        before = [ "nginx.service" ];
        serviceConfig = {
          ExecStart = "${pkgs.python3}/bin/python3 ${oauth2}";
          RuntimeDirectory = "stub-oauth2";
          RuntimeDirectoryMode = "0755";
        };
      };
    };
}
