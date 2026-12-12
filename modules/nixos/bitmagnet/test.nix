# ./web.nix in ../lan-front's vhosts against a stub bitmagnet
# (checks.x86_64-linux.bitmagnet): the same nginx vhosts and rules som
# serves, in a NixOS container, with a python stub on the backend port
# answering 200 "upstream <method> <path> cookie=<Cookie>" and a stub
# oauth2-proxy on its unix socket (../lan-front/test-stubs.nix).
# Public vhost (plain HTTP on publicPort here, TLS on som): no session ->
# 307 to /oauth2/start (oauth2-proxy -> pocket-id); a session -> the
# backend, without the cookie; the same 404/415 refusals as the LAN port.
# Covered: listed Host names pass, any other Host (DNS rebinding) and none
# get 444 (connection closed); /debug, /metrics, /import are 404 at the
# front; /graphql passes GET and POST application/json (with charset),
# refuses multipart/form-data, text/plain, urlencoded and no type with 415.
# The Fetch Metadata gate on both vhosts (cross-site 403, curl and
# same-origin pass). Also the rendered settings (handler list, CORS origin) and unit
# hardening keys. bitmagnet itself, postgres and the ZFS quota are not
# covered (no zfs in containers); they are checked live after a deploy.
{ pkgs }:
let
  inherit (pkgs) lib;
  port = 3333;
  backendPort = 3335;
  publicPort = 8443;
  web = import ./web.nix { inherit lib; } {
    backend = "127.0.0.1:${toString backendPort}";
    lanOrigin = "http://som.lan:${toString port}";
  };
  stubs = import ../lan-front/test-stubs.nix { inherit pkgs; };
  vhosts = import ../lan-front/vhosts.nix { inherit lib; } {
    name = "bitmagnet";
    inherit port;
    inherit (web) locations;
    hostNames = [
      "som.lan"
      "127.0.0.1"
    ];
    public = stubs.public {
      host = "bitmagnet.example";
      port = publicPort;
    };
  };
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
    # The Fetch Metadata gate as ../lan-front applies it (LAN + public vhost).
    imports = [ ../../../hyperhermes/modules/exposure.nix ];
    services.hyperhermes.exposure = {
      enable = true;
      fetchMetadataGate.virtualHosts = [
        "bitmagnet"
        "bitmagnet-public"
      ];
    };
    networking.firewall.enable = false;
    services.nginx = {
      enable = true;
      inherit (web) appendHttpConfig;
      inherit (vhosts) virtualHosts;
    };
    systemd.services = stubs.services { inherit backendPort; };
    environment.systemPackages = [ pkgs.curl ];
  };
  testScript = ''
    som.wait_for_unit("nginx.service")
    som.wait_for_unit("stub.service")
    som.wait_for_open_port(${toString port})
    som.wait_for_open_port(${toString backendPort})
    som.wait_for_unit("stub-oauth2.service")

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

    pub = "http://127.0.0.1:${toString publicPort}"
    ph = "-H 'Host: bitmagnet.example'"
    ok = "-H 'Cookie: _stub_session=ok'"

    with subtest("public: no session -> pocket-id login"):
        for p in ["/webui/", "/graphql?query=%7B__typename%7D", "/torznab/api?t=caps", "/"]:
            out = som.succeed(f"curl -s -o /dev/null -w '%{{http_code}} %{{redirect_url}}' {ph} '{pub}{p}'")
            assert out.startswith("307 https://bitmagnet.example/oauth2/start?rd=https://bitmagnet.example/"), (p, out)
        out = som.succeed(f"curl -s -o /dev/null -w '%{{http_code}} %{{redirect_url}}' {ph} {pub}/oauth2/start")
        assert out.startswith("302 https://id.example/authorize"), out
        c = code(f"{ph} -H 'Cookie: _stub_session=forged' {pub}/webui/")
        assert c == "307", c

    with subtest("public: session -> backend, cookie stripped"):
        out = som.succeed(f"curl -sf {ph} {ok} {pub}/webui/")
        assert out.startswith("upstream GET /webui/ cookie=None"), out
        c = code(f"{ph} {ok} -H 'Content-Type: application/json' --data '{{}}' {pub}/graphql")
        assert c == "200", c

    with subtest("public: same refusals as the LAN port"):
        for p in ["/debug/pprof/", "/metrics", "/import"]:
            assert code(f"{ph} {ok} '{pub}{p}'") == "404", p
        c = code(f"{ph} {ok} -H 'Content-Type: text/plain' --data '{{}}' {pub}/graphql")
        assert c == "415", c
        c = code(f"{ph} {ok} -F 'operations={{}}' {pub}/graphql")
        assert c == "415", c

    with subtest("Fetch Metadata gate: cross-site browser requests 403, no headers / same-origin / navigation pass"):
        for base, hh in [(base, "-H 'Host: som.lan'"), (pub, ph + " " + ok)]:
            p = "/webui/"
            assert code(f"{hh} '{base}{p}'") == "200", ("no Sec-Fetch", base)
            assert code(f"{hh} -H 'Sec-Fetch-Site: same-origin' -H 'Sec-Fetch-Mode: cors' -H 'Sec-Fetch-Dest: empty' '{base}{p}'") == "200", ("same-origin", base)
            assert code(f"{hh} -H 'Sec-Fetch-Site: cross-site' -H 'Sec-Fetch-Mode: navigate' -H 'Sec-Fetch-Dest: document' '{base}{p}'") == "200", ("navigate", base)
            for mode, dest, extra in [("no-cors", "image", ""), ("cors", "empty", ""), ("navigate", "document", "-X POST"), ("navigate", "iframe", "")]:
                c = code(f"{hh} {extra} -H 'Sec-Fetch-Site: cross-site' -H 'Sec-Fetch-Mode: {mode}' -H 'Sec-Fetch-Dest: {dest}' '{base}{p}'")
                assert c == "403", (base, mode, dest, extra, c)
                c = code(f"{hh} {extra} -H 'Sec-Fetch-Site: same-site' -H 'Sec-Fetch-Mode: {mode}' -H 'Sec-Fetch-Dest: {dest}' '{base}{p}'")
                assert c == "403", ("same-site", base, mode, dest, extra, c)
  '';
}
