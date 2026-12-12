# ./web.nix against a stub bitmagnet (checks.x86_64-linux.bitmagnet): the
# same nginx vhosts and rules som serves, in a NixOS container, with a
# python stub on the backend port answering 200 "upstream <method> <path>".
# Covered: listed Host names pass, any other Host (DNS rebinding) and none
# get 444 (connection closed); /debug, /metrics, /import are 404 at the
# front; /graphql passes GET and POST application/json (with charset),
# refuses multipart/form-data, text/plain, urlencoded and no type with 415.
# Also the rendered settings (handler list, CORS origin) and unit
# hardening keys. bitmagnet itself, postgres and the ZFS quota are not
# covered (no zfs in containers); they are checked live after a deploy.
{ pkgs }:
let
  inherit (pkgs) lib;
  port = 3333;
  backendPort = 3335;
  web = import ./web.nix { inherit lib; } {
    backend = "127.0.0.1:${toString backendPort}";
    inherit port;
    hostNames = [
      "som.lan"
      "127.0.0.1"
    ];
    lanOrigin = "http://som.lan:${toString port}";
  };
  stub = pkgs.writeText "stub.py" ''
    import http.server
    class H(http.server.BaseHTTPRequestHandler):
        def answer(self):
            n = int(self.headers.get("Content-Length") or 0)
            if n:
                self.rfile.read(n)
            body = f"upstream {self.command} {self.path}\n".encode()
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        do_GET = do_POST = do_HEAD = answer
    http.server.HTTPServer(("127.0.0.1", ${toString backendPort}), H).serve_forever()
  '';
in
assert web.settings.http_server.options == [
  "cors"
  "graphql"
  "health"
  "torznab"
  "webui"
];
assert web.settings.http_server.cors.allowed_origins == [ "http://som.lan:3333" ];
assert web.serviceConfig.CapabilityBoundingSet == "";
pkgs.testers.runNixOSTest {
  name = "bitmagnet";
  globalTimeout = 600;
  containers.som = {
    networking.firewall.enable = false;
    services.nginx = {
      enable = true;
      inherit (web.nginx) appendHttpConfig virtualHosts;
    };
    systemd.services.stub = {
      wantedBy = [ "multi-user.target" ];
      serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 ${stub}";
    };
    environment.systemPackages = [ pkgs.curl ];
  };
  testScript = ''
    som.wait_for_unit("nginx.service")
    som.wait_for_unit("stub.service")
    som.wait_for_open_port(${toString port})
    som.wait_for_open_port(${toString backendPort})

    def code(args):
        return som.succeed(
            f"curl -s -o /dev/null -w '%{{http_code}}' {args} || true"
        ).strip()

    base = "http://127.0.0.1:${toString port}"

    with subtest("allowed hosts reach the upstream"):
        for h in ["som.lan", "som.lan:${toString port}", "127.0.0.1"]:
            out = som.succeed(f"curl -sf -H 'Host: {h}' {base}/webui")
            assert out.startswith("upstream GET /webui"), (h, out)

    with subtest("other hosts are dropped (444: no response)"):
        for h in ["rebind.evil.example", "rebind.evil.example:${toString port}", "som.lan.evil.example", "10.9.9.9"]:
            c = code(f"-H 'Host: {h}' {base}/webui")
            assert c == "000", (h, c)
        # HTTP/1.0 without Host.
        c = code(f"-0 -H 'Host:' {base}/webui")
        assert c == "000", c

    with subtest("disabled handlers are 404 at the front"):
        for p in ["/debug/pprof/", "/debug/pprof/cmdline", "/metrics", "/import", "/DEBUG/pprof/", "/metrics?x=1"]:
            c = code(f"-X POST -H 'Host: som.lan' '{base}{p}'")
            assert c == "404", (p, c)
            c = code(f"-H 'Host: som.lan' '{base}{p}'")
            assert c == "404", (p, c)

    with subtest("graphql: GET and JSON POST pass"):
        assert code(f"-H 'Host: som.lan' '{base}/graphql?query=%7B__typename%7D'") == "200"
        for t in ["application/json", "application/json; charset=utf-8", "Application/JSON"]:
            c = code(f"-H 'Host: som.lan' -H 'Content-Type: {t}' --data '{{}}' {base}/graphql")
            assert c == "200", (t, c)

    with subtest("graphql: other POST types are 415"):
        c = code(f"-H 'Host: som.lan' -F 'operations={{}}' -F 'map={{}}' {base}/graphql")
        assert c == "415", ("multipart", c)
        for t in ["text/plain", "application/x-www-form-urlencoded", "application/jsonx", "text/plain; x=application/json"]:
            c = code(f"-H 'Host: som.lan' -H 'Content-Type: {t}' --data '{{}}' {base}/graphql")
            assert c == "415", (t, c)
        c = code(f"-X POST -H 'Host: som.lan' -H 'Content-Type:' {base}/graphql")
        assert c == "415", ("none", c)
        c = code(f"-X PUT -H 'Host: som.lan' -H 'Content-Type: application/json' --data '{{}}' {base}/graphql")
        assert c == "415", ("PUT", c)
  '';
}
