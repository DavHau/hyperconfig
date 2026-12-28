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
# With the login down its callback's query stays out of nginx's error log.
# The Fetch Metadata gate on both vhosts (cross-site 403, curl and
# same-origin pass). Also the rendered settings (handler list, CORS origin) and unit
# hardening keys, and som's patched package (./package.nix: its Go test of
# the numeric Torznab <category> runs in the build). The "Play in Webtor" button (webtorUrl): the stub serves
# a UI-like page at /webui/torrents with hostile magnets (quotes, markup,
# &, an injected javascript: try) plus one added and one changed later
# by script; nginx must inject the script into that HTML only, and
# headless Chromium, through the real vhost, must render one button per
# magnet whose href is exactly
# <webtor>/ext/magnet?url=<encodeURIComponent(magnet)>, target _blank, rel
# noopener noreferrer, and no element the magnets smuggled in (screenshot
# in the test's output). bitmagnet itself, postgres and the ZFS quota are
# not covered (no zfs in containers); they are checked live after a deploy.
{ pkgs }:
let
  inherit (pkgs) lib;
  port = 3333;
  backendPort = 3335;
  publicPort = 8443;
  web = import ./web.nix { inherit lib; } {
    backend = "127.0.0.1:${toString backendPort}";
    lanOrigin = "http://som.lan:${toString port}";
    webtorUrl = "https://webtor.example";
  };
  # A stand-in for the web UI's result rows: magnets with hostile names.
  uiPage = pkgs.writeText "bitmagnet-ui.html" ''
    <!doctype html>
    <html><head><title>bitmagnet</title><base href="/webui/"></head>
    <body>
    <table id="results">
    <tr><td>plain</td><td><a id="m1" href="magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&amp;dn=Big+Movie&amp;tr=udp%3A%2F%2Ft.example%3A80"><span>M</span></a></td></tr>
    <tr><td>hostile</td><td><a id="m2" href="magnet:?xt=urn:btih:89abcdef0123456789abcdef0123456789abcdef&amp;dn=%22%3E%3Cimg%20src%3Dx%20onerror%3Dalert(1)%3E&#39;&quot;&gt;&lt;b id=&quot;pwn&quot;&gt;"><span>M</span></a></td></tr>
    </table>
    <script>
    setTimeout(function () {
      var tr = document.createElement("tr"), td = document.createElement("td"), a = document.createElement("a");
      a.id = "m3";
      a.href = "magnet:?xt=urn:btih:fedcba9876543210fedcba9876543210fedcba98&dn=late&x=javascript:alert(1)";
      a.textContent = "M";
      td.appendChild(a); tr.appendChild(td);
      document.getElementById("results").appendChild(tr);
      document.getElementById("m1").setAttribute("href", "magnet:?xt=urn:btih:00112233445566778899aabbccddeeff00112233&dn=moved");
    }, 300);
    </script>
    </body></html>
  '';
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
    systemd.services = stubs.services {
      inherit backendPort;
      pages."/webui/torrents" = uiPage;
    };
    networking.hosts."127.0.0.1" = [ "som.lan" ];
    environment.systemPackages = [
      pkgs.curl
      pkgs.chromium
    ];
    # Builds som's patched bitmagnet, whose postCheck runs the Go test of
    # ./torznab-numeric-category.patch (numeric Torznab <category>).
    system.extraDependencies = [ (import ./package.nix { inherit pkgs; }) ];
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

    lan = "http://127.0.0.1:${toString port}"
    with subtest("public: the login down, its callback's query is not in the error log"):
        som.succeed("systemctl stop stub-oauth2.service")
        assert code(f"{ph} '{pub}/oauth2/callback?code=marker-code&state=marker-state'") == "502"
        # nor would the 502 page's next request bring it along
        head = som.succeed(f"curl -s -o /dev/null -D - {ph} '{pub}/oauth2/callback?code=x'").lower()
        assert "referrer-policy: strict-origin" in head, f"no Referrer-Policy on the callback: {head}"
        # an app page does log the login's failure
        assert code(f"{ph} '{pub}/webui/?page=marker-page'") == "500"
        som.wait_until_succeeds("journalctl _SYSTEMD_UNIT=nginx.service -o cat --no-pager | grep -F marker-page", timeout=30)
        errors = som.succeed("journalctl _SYSTEMD_UNIT=nginx.service -o cat --no-pager")
        assert "marker-code" not in errors and "marker-state" not in errors, "the callback's query is in the error log"
        som.succeed("systemctl start stub-oauth2.service")
        som.wait_until_succeeds(f"curl -s -o /dev/null -w '%{{http_code}}' {ph} {pub}/webui/ | grep -x 307", timeout=30)

    with subtest("webtor button: script injected into the UI's HTML only, served same-origin"):
        page = som.succeed(f"curl -sf -H 'Host: som.lan' {lan}/webui/torrents")
        assert '<script src="/webui-webtor-button.js" defer></script></head>' in page, page[:400]
        assert page.count("webui-webtor-button.js") == 1, page
        out = som.succeed(f"curl -sf -H 'Host: som.lan' {lan}/webui/app.json")
        assert out.startswith("upstream GET /webui/app.json") and "script" not in out, out
        js = som.succeed(f"curl -sf -D - -H 'Host: som.lan' {lan}/webui-webtor-button.js")
        assert "Content-Type: text/javascript" in js and "nosniff" in js, js[:300]
        assert 'var base = "https://webtor.example";' in js, js[:600]
        # public: the script and the page sit behind the login like the rest
        c = code(f"{ph} {pub}/webui-webtor-button.js")
        assert c == "307", c
        page = som.succeed(f"curl -sf {ph} {ok} {pub}/webui/torrents")
        assert "webui-webtor-button.js" in page, page[:400]
        assert code(f"{ph} {ok} {pub}/webui-webtor-button.js") == "200"

    with subtest("webtor button: rendered by a browser, one per magnet, magnet only URI-encoded"):
        import json, urllib.parse
        chrome = ("chromium --headless=new --no-sandbox --disable-gpu --disable-dev-shm-usage --no-first-run "
                  "--user-data-dir=/tmp/chrome --virtual-time-budget=5000")
        dom = som.succeed(f"{chrome} --dump-dom http://som.lan:${toString port}/webui/torrents 2>/dev/null")
        som.succeed(f"{chrome} --window-size=900,300 --screenshot=/tmp/webtor-button.png "
                    f"http://som.lan:${toString port}/webui/torrents 2>/dev/null")
        import base64
        png = som.succeed("base64 -w0 /tmp/webtor-button.png")
        (som.out_dir / "webtor-button.png").write_bytes(base64.b64decode(png))
        from html.parser import HTMLParser
        class P(HTMLParser):
            def __init__(self):
                super().__init__()
                self.links = []
                self.ids = []
            def handle_starttag(self, tag, attrs):
                a = dict(attrs)
                if "id" in a:
                    self.ids.append(a["id"])
                if tag in ("img", "b"):
                    self.ids.append("TAG:" + tag)
                if tag == "a":
                    self.links.append(a)
        p = P()
        p.feed(dom)
        magnets = [a for a in p.links if (a.get("href") or "").startswith("magnet:")]
        buttons = [a for a in p.links if "data-webtor-play" in a]
        assert len(magnets) == 3, (magnets, dom)
        assert len(buttons) == 3, (buttons, dom)
        assert "pwn" not in p.ids and "TAG:img" not in p.ids and "TAG:b" not in p.ids, (p.ids, dom)
        for m, b in zip(magnets, buttons):
            want = "https://webtor.example/ext/magnet?url=" + urllib.parse.quote(m["href"], safe="-_.!~*'()")
            assert b["href"] == want, (b["href"], want)
            assert b.get("target") == "_blank" and b.get("rel") == "noopener noreferrer", b
            assert urllib.parse.parse_qs(urllib.parse.urlsplit(b["href"]).query)["url"] == [m["href"]], b
        print(json.dumps(buttons, indent=1))
  '';
}
