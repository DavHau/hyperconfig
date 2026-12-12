# ./web.nix in ../lan-front's vhosts against a stub Tribler
# (checks.x86_64-linux.tribler), as som serves it, in a NixOS container:
# the stub backend echoes "upstream <method> <path> cookie=<Cookie>
# key=<X-Api-Key>", the oauth2-proxy stand-in is ../lan-front/test-stubs.nix.
# Covered: the read/search allowlist passes with the key injected
# server-side (a client's own key and cookie are replaced/stripped);
# downloads, settings, files, shutdown, torrentinfo, createtorrent, tags,
# upgrades and the per-torrent health check (it starts swarm work) are
# 403; the Fetch Metadata gate on both vhosts; Host allowlist (444 otherwise); the public vhost sends
# a request without session to the pocket-id login and passes one with a
# session, with the same 403s. Tribler itself (and its egress) is checked
# live after a deploy.
{ pkgs }:
let
  inherit (pkgs) lib;
  port = 3336;
  backendPort = 3337;
  publicPort = 8443;
  keyInclude = pkgs.writeText "key.conf" ''
    proxy_set_header X-Api-Key "testkey";
  '';
  web = import ./web.nix { inherit lib; } {
    backend = "127.0.0.1:${toString backendPort}";
    inherit keyInclude;
  };
  stubs = import ../lan-front/test-stubs.nix { inherit pkgs; };
  vhosts = import ../lan-front/vhosts.nix { inherit lib; } {
    name = "tribler";
    inherit port;
    inherit (web) locations;
    hostNames = [
      "som.lan"
      "127.0.0.1"
    ];
    public = stubs.public {
      host = "tribler.example";
      port = publicPort;
    };
  };
in
pkgs.testers.runNixOSTest {
  name = "tribler";
  globalTimeout = 600;
  containers.som = {
    # The Fetch Metadata gate as ../lan-front applies it (LAN + public vhost).
    imports = [ ../../../hyperhermes/modules/exposure.nix ];
    services.hyperhermes.exposure = {
      enable = true;
      fetchMetadataGate.virtualHosts = [
        "tribler"
        "tribler-public"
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
    som.wait_for_unit("stub-oauth2.service")
    som.wait_for_open_port(${toString port})
    som.wait_for_open_port(${toString backendPort})

    def code(args):
        return som.succeed(
            f"curl -s -o /dev/null -w '%{{http_code}}' {args} || true"
        ).strip()

    lan = "http://127.0.0.1:${toString port}"
    pub = "http://127.0.0.1:${toString publicPort}"
    h = "-H 'Host: som.lan'"
    ph = "-H 'Host: tribler.example'"
    ok = "-H 'Cookie: _stub_session=ok'"

    allowed = [
        ("GET", "/api/metadata/search/local?fts_text=ubuntu&first=1&last=5"),
        ("GET", "/api/metadata/search/completions?q=ubu"),
        ("GET", "/api/metadata/torrents/popular"),
        ("PUT", "/api/search/remote?fts_text=ubuntu"),
        ("GET", "/api/statistics/tribler"),
        ("GET", "/api/statistics/ipv8"),
        ("GET", "/api/events"),
        ("GET", "/api/ipv8/overlays"),
        ("GET", "/ui/index.html"),
        ("GET", "/docs"),
        ("GET", "/"),
    ]
    refused = [
        ("GET", "/api/settings"),
        ("POST", "/api/settings"),
        ("GET", "/api/downloads"),
        ("PUT", "/api/downloads"),
        ("DELETE", "/api/downloads/" + "a" * 40),
        ("PATCH", "/api/downloads/" + "a" * 40),
        ("GET", "/api/files/browse?path=/"),
        ("PUT", "/api/shutdown"),
        ("POST", "/api/torrentinfo/uri"),
        ("PUT", "/api/torrentinfo/file"),
        ("POST", "/api/createtorrent"),
        ("PUT", "/api/metadata/torrents/" + "a" * 40 + "/tags"),
        ("GET", "/api/metadata/torrents/" + "a" * 40 + "/health?timeout=99999"),
        ("POST", "/api/versioning/upgrade"),
        ("PUT", "/api/statistics/dirspace"),
        ("GET", "/api/events/info"),
        ("PUT", "/api/rss"),
        ("GET", "/api/logging"),
        ("POST", "/api/search/remote"),
        ("PUT", "/api/ipv8/dht/values/x"),
        ("GET", "/api/metadata/search/local/../../settings"),
        ("GET", "/API/settings"),
        ("GET", "/api/statistics/tribler/../../settings"),
        ("GET", "/api/downloads%2F..%2Fstatistics/tribler"),
        ("GET", "/api/statistics%2Ftribler/..%2F..%2Fsettings"),
    ]

    with subtest("LAN: allowlist passes, key injected, client key and cookie dropped"):
        for m, p in allowed:
            out = som.succeed(
                f"curl -sf -X {m} {h} -H 'X-Api-Key: mine' -H 'Cookie: api_key=mine' '{lan}{p}'"
            )
            assert out.startswith(f"upstream {m} "), (m, p, out)
            assert out.rstrip().endswith("cookie=None key=testkey"), (m, p, out)

    with subtest("LAN: everything else is 403"):
        for m, p in refused:
            c = code(f"-X {m} {h} --path-as-is '{lan}{p}'")
            assert c == "403", (m, p, c)

    with subtest("LAN: other hosts are dropped (444)"):
        for host in ["rebind.evil.example", "tribler.example", "10.9.9.9"]:
            c = code(f"-H 'Host: {host}' {lan}/api/statistics/tribler")
            assert c == "000", (host, c)

    with subtest("public: no session -> pocket-id login"):
        out = som.succeed(f"curl -s -o /dev/null -w '%{{http_code}} %{{redirect_url}}' {ph} '{pub}/ui/'")
        assert out.startswith("307 https://tribler.example/oauth2/start?rd=https://tribler.example/ui/"), out
        out = som.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' -X PUT {ph} '{pub}/api/search/remote?fts_text=x'")
        assert out == "307", out

    with subtest("public: session -> allowlist passes, the rest 403"):
        out = som.succeed(f"curl -sf {ph} {ok} '{pub}/api/statistics/tribler'")
        assert out.rstrip().endswith("cookie=None key=testkey"), out
        for m, p in refused[:6]:
            c = code(f"-X {m} {ph} {ok} '{pub}{p}'")
            assert c == "403", (m, p, c)

    with subtest("Fetch Metadata gate: cross-site browser requests 403, no headers / same-origin / navigation pass"):
        for base, hh in [(lan, "-H 'Host: som.lan'"), (pub, ph + " " + ok)]:
            p = "/api/statistics/tribler"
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
