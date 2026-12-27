# ./front.nix in ../lan-front's vhosts against a stub Webtor
# (checks.x86_64-linux.webtor): the same nginx vhosts and rules som serves,
# in a NixOS container, a python stub on the backend port answering 200
# "upstream <method> <path> cookie=<Cookie>" and the stub oauth2-proxy
# (../lan-front/test-stubs.nix).
# Covered: public vhost: the app behind the gate (307 without a session,
# backend with one, cookie `session` passed, the gate's stripped), the
# landing (a plain GET/HEAD of / and of a language root is a relative 302
# to Discover before the gate, followed with a session it ends on Discover;
# POSTs to /, /?home and /?status=... still reach the app), the
# account routes refused; the Stremio add-on paths (/token/<uuid>/stremio/
# manifest/catalog/stream/meta/resolve) and /torrent-http-proxy/ reach the
# backend WITHOUT a session, other /token/ paths, other /stremio/ paths
# and malformed tokens do not; the manifest passes unchanged (its catalogs
# are named by ./web-ui-vault-catalog.patch);
# encoded traversal is refused; the add-on
# rate limit answers 429. LAN port: only /api/, the file links and the
# add-on; the UI is 403. The add-on's resolve for a torrent Webtor has not
# stored: ./web-ui.nix's build runs the regression tests (a stub rest-api
# that 404s until the bare magnet is POSTed; the file pick must store it
# first; the store outlives a cancelled request; a Torznab stub's UHD
# results survive the cap), and the binary the container mounts is that
# build; that binary has the WEBTOR_EXTERNAL_AUTH switch (no open-instance
# banner, its Go test in checkPhase). Not covered (live only): Webtor itself, the
# provision unit's rows, the Torznab search and the pasta forward; they
# are checked on som (docs/stremio-webtor.md, Verification).
{ pkgs }:
let
  inherit (pkgs) lib;
  port = 3340;
  backendPort = 3341;
  publicPort = 8443;
  front = import ./front.nix { inherit lib; } {
    backend = "127.0.0.1:${toString backendPort}";
  };
  stubs = import ../lan-front/test-stubs.nix { inherit pkgs; };
  # what ./default.nix mounts over the image's web-ui
  webUi = pkgs.callPackage ./web-ui.nix { };
  # the patched web-ui's manifest shape (named catalogs); the front only
  # passes it through (the real manifest: ./native-test.nix)
  manifestTok = "11111111-2222-4333-8444-555555555555";
  manifest = pkgs.writeText "manifest.json" ''{"id":"org.stremio.webtor.io","name":"Webtor.io","version":"0.2.0","catalogs":[{"type":"movie","id":"webtor-vault","name":"Vault"},{"type":"series","id":"webtor-vault","name":"Vault"},{"type":"movie","id":"Webtor.io","name":"Webtor"},{"type":"series","id":"Webtor.io","name":"Webtor"}],"resources":["stream","catalog","meta"],"types":["movie","series"]}'';
  vhosts = import ../lan-front/vhosts.nix { inherit lib; } {
    name = "webtor";
    inherit port;
    inherit (front) locations lanLocations publicLocations;
    passCookies = [ "session" ];
    hostNames = [
      "som.lan"
      "127.0.0.1"
    ];
    public = stubs.public {
      host = "webtor.example";
      port = publicPort;
    };
  };
in
pkgs.testers.runNixOSTest {
  name = "webtor";
  globalTimeout = 600;
  containers.som = {
    imports = [ ../../../hyperhermes/modules/exposure.nix ];
    services.hyperhermes.exposure = {
      enable = true;
      fetchMetadataGate.virtualHosts = [
        "webtor"
        "webtor-public"
      ];
    };
    networking.firewall.enable = false;
    services.nginx = {
      enable = true;
      appendHttpConfig = front.appendHttpConfig + vhosts.httpConfig;
      inherit (vhosts) virtualHosts;
    };
    systemd.services = stubs.services {
      inherit backendPort;
      pages."/token/${manifestTok}/stremio/manifest.json" = manifest;
      # Discover's title as upstream renders it (the real page:
      # ./native-test.nix)
      pages."/discover" = pkgs.writeText "discover.html" "<html><head><title>Discover | Webtor.io</title></head><body id=\"discover-page\"></body></html>";
    };
    environment.systemPackages = [
      pkgs.curl
      pkgs.binutils
    ];
    environment.etc."webtor-web-ui".source = "${webUi}/bin/web-ui";
  };
  testScript = ''
    import json
    som.wait_for_unit("nginx.service")
    som.wait_for_unit("stub.service")
    som.wait_for_open_port(${toString port})
    som.wait_for_open_port(${toString backendPort})
    som.wait_for_unit("stub-oauth2.service")

    def code(args):
        return som.succeed(
            f"curl -s -o /dev/null -w '%{{http_code}}' {args} || true"
        ).strip()

    lan = "http://127.0.0.1:${toString port}"
    lh = "-H 'Host: som.lan'"
    pub = "http://127.0.0.1:${toString publicPort}"
    ph = "-H 'Host: webtor.example'"
    ok = "-H 'Cookie: _stub_session=ok; session=abc'"
    tok = "0f0e0d0c-1b2a-4c3d-8e9f-a1b2c3d4e5f6"
    addon = [
        f"/token/{tok}/stremio/manifest.json",
        f"/token/{tok}/stremio/catalog/movie/webtor.json",
        f"/token/{tok}/stremio/stream/movie/tt1727587.json",
        f"/token/{tok}/stremio/meta/movie/tt1727587.json",
        f"/token/{tok}/stremio/resolve/eyJhbGciOiJIUzI1NiJ9.e30.sig",
        "/torrent-http-proxy/08ada5a7a6183aae1e09d831df6748d566095a10/Sintel/Sintel.mp4?token=x",
    ]

    with subtest("public: the app is behind pocket-id"):
        for p in ["/discover", "/?home", "/ea69e4ca8642766ba3bfa2b0267e2cc53777afb2", "/profile", "/stremio/manifest.json", "/api/v1/library", f"/token/{tok}/api/v1/library"]:
            out = som.succeed(f"curl -s -o /dev/null -w '%{{http_code}} %{{redirect_url}}' {ph} '{pub}{p}'")
            assert out.startswith("307 https://webtor.example/oauth2/start"), (p, out)

    with subtest("landing: a plain visit of / (and a language root) goes to Discover"):
        # before the gate: without a session / -> /discover -> the login,
        # which comes back to /discover
        for p, want in [("/", "/discover"), ("/de/", "/de/discover"), ("/de", "/de/discover")]:
            for args in [ph, f"{ph} {ok}", f"-I {ph}"]:
                out = som.succeed(f"curl -s -o /dev/null -w '%{{http_code}} %{{header_json}}' {args} '{pub}{p}'")
                c, hdrs = out.split(" ", 1)
                assert c == "302" and json.loads(hdrs)["location"] == [want], (p, args, out)
        out = som.succeed(f"curl -s -o /dev/null -w '%{{http_code}} %{{redirect_url}}' {ph} '{pub}/discover'")
        assert out == "307 https://webtor.example/oauth2/start?rd=https://webtor.example/discover", out
        # signed in, following the redirect: Discover's page
        out = som.succeed(f"curl -sfL {ph} {ok} '{pub}/'")
        assert "<title>Discover | Webtor.io</title>" in out, out
        out = som.succeed(f"curl -sfL -o /dev/null -w '%{{url_effective}}' {ph} {ok} '{pub}/'")
        assert out == f"{pub}/discover", out

    with subtest("landing: the home page's own requests still reach the app"):
        # the magnet/upload forms POST to / (and /de/); a failed one comes
        # back as /?status=error...; the old front page is /?home
        for m, p in [("POST", "/"), ("POST", "/de/"), ("GET", "/?home"), ("GET", "/?status=error&err=x"), ("GET", "/de/?home"), ("GET", "/de/x")]:
            out = som.succeed(f"curl -sf -X {m} {ph} {ok} '{pub}{p}'")
            assert out.startswith(f"upstream {m} {p} cookie=session=abc "), (m, p, out)
        out = som.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' {ph} {ok} '{pub}/discover'")
        assert out == "200", out

    with subtest("public: a session reaches the app, Webtor's cookie only"):
        out = som.succeed(f"curl -sf {ph} {ok} {pub}/ea69e4ca8642766ba3bfa2b0267e2cc53777afb2")
        assert out.startswith("upstream GET /ea69e4ca8642766ba3bfa2b0267e2cc53777afb2 cookie=session=abc "), out

    with subtest("public: account routes refused even with a session"):
        for m, p in [("POST", "/profile/password"), ("POST", "/profile/delete"), ("GET", "/profile/export"), ("POST", "/profile/email"), ("POST", "/stremio/url/regenerate"), ("POST", "/stremio/url/generate")]:
            for pre in ["", "/ru", "/es", f"/token/{tok}", f"/de/token/{tok}"]:
                c = code(f"-X {m} {ph} {ok} '{pub}{pre}{p}'")
                assert c == "403", (pre + p, c)
        assert code(f"{ph} {ok} '{pub}/Profile/Export'") == "403"
        assert code(f"{ph} {ok} '{pub}//ru//profile/export'") == "403"
        assert code(f"{ph} {ok} '{pub}/ru/profile%2Fexport'") == "403"
        assert code(f"-X POST {ph} {ok} '{pub}/profile/settings'") == "200"

    with subtest("add-on and file links: no gate, on both vhosts"):
        for base, hh in [(pub, ph), (lan, lh)]:
            for p in addon:
                out = som.succeed(f"curl -sf {hh} '{base}{p}'")
                assert out.startswith(f"upstream GET {p} cookie=None"), (base, p, out)

    with subtest("manifest: passed through, catalogs named (Nuvio requires it)"):
        import json
        for base, hh in [(pub, ph), (lan, lh)]:
            m = json.loads(som.succeed(f"curl -sf {hh} '{base}/token/${manifestTok}/stremio/manifest.json'"))
            assert [c.get("name") for c in m["catalogs"]] == ["Vault", "Vault", "Webtor", "Webtor"], m
            assert m["name"] == "Webtor.io" and m["id"] == "org.stremio.webtor.io", m

    with subtest("not the add-on: other token routes, bad tokens, traversal"):
        for p in [
            f"/token/{tok}/api/v1/library",
            f"/token/{tok}/profile/export",
            f"/token/{tok}/stremio/url/regenerate",
            f"/token/{tok}/stremio/manifest.json/x",
            "/token/not-a-uuid/stremio/manifest.json",
            f"/token/{tok}x/stremio/manifest.json",
        ]:
            out = som.succeed(f"curl -s -o /dev/null -w '%{{http_code}} %{{redirect_url}}' {ph} '{pub}{p}'")
            assert out.startswith("307 ") or (out.startswith("403") and ("/profile/" in p or "/stremio/url/" in p)), (p, out)
        for p in [
            f"/token/{tok}/stremio/stream/..%2f..%2fapi/v1/library",
            f"/token/{tok}/stremio/stream/%2e%2e/%2e%2e/api",
            f"/token/{tok}/stremio/meta/../../../profile/export",
            "/torrent-http-proxy/..%2Fprofile",
        ]:
            c = code(f"--path-as-is {ph} '{pub}{p}'")
            assert c in ("400", "403", "307"), (p, c)
            out = som.succeed(f"curl -s --path-as-is {ph} '{pub}{p}' || true")
            assert "upstream" not in out, (p, out)

    with subtest("LAN port: API and add-on only"):
        assert code(f"{lh} {lan}/") == "403"
        assert code(f"{lh} {lan}/ea69e4ca8642766ba3bfa2b0267e2cc53777afb2") == "403"
        assert code(f"{lh} {lan}/profile") == "403"
        out = som.succeed(f"curl -sf {lh} -H 'Authorization: Bearer k' {lan}/api/v1/library")
        assert out.startswith("upstream GET /api/v1/library"), out
        for q in ["/api/../profile/export", "/api/%2e%2e/profile", "/api/v1/..%2fprofile"]:
            assert code(f"--path-as-is {lh} '{lan}{q}'") in ("400", "403"), q

    with subtest("add-on resolve stores an unknown torrent's magnet first"):
        # ${webUi} passed its checkPhase (TestPickPrimaryFileIdxStoresAnUnknownTorrent,
        # TestStoreOutlivesACancelledRequest, TestTorznabStreamKeepsUHD);
        # this is that binary, with the patched code paths in it.
        for marker in ["failed to register the torrent", "warm-up store failed", "metadata store failed, trying again", "dropped torznab results naming another episode"]:
            out = som.succeed(f"strings /etc/webtor-web-ui | grep -c '{marker}' || true").strip()
            assert out != "0", (marker, out)

    with subtest("open-instance banner: the mounted web-ui has the switch"):
        # the stub backend renders no pages; ${webUi}'s checkPhase runs
        # TestExternalAuthHidesOpenInstanceBanner, checks.webtor-native
        # asserts the real front page; ./default.nix sets the env.
        out = som.succeed("strings /etc/webtor-web-ui | grep -c WEBTOR_EXTERNAL_AUTH || true").strip()
        assert out != "0", out

    with subtest("add-on rate limit"):
        codes = som.succeed(
            f"for i in $(seq 1 120); do curl -s -o /dev/null -w '%{{http_code}}\\n' {ph} '{pub}/token/{tok}/stremio/manifest.json'; done"
        ).split()
        assert "429" in codes, codes
        assert codes[0] == "200", codes
  '';
}
