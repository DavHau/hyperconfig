# The per-person Nuvio add-on in a VM (checks.x86_64-linux.nuvio-addon):
# ./default.nix as som runs it (exposure in local mode: the short host on
# plain HTTP), Webtor's public vhost rendered by ../lan-front/vhosts.nix
# with the stub oauth2-proxy (../lan-front/test-stubs.nix, which names the
# account), and stub backends (./test-stub.py: Webtor, subtitle-ai, dubd,
# Cinemeta and OpenSubtitles). The shared tokens are made at boot by the
# generators' own scripts.
# Covered: the setup page behind the gate (signed out -> login; per account
# its own link and QR; admin list; reset, revoke, restore; CSRF, Origin and
# non-admin refusals; not on the LAN port); the short link gives one
# manifest with catalogs, meta, streams and subtitles; Cinemeta's redirects
# (a catalog served after one on its origin; to loopback, an IP literal, a
# host off `redirectDomains` or one resolving to loopback refused, at most
# three); streams in order
# (vault, [WT], dub), entries still naming a shared token or not
# rewritable dropped; playback through the person's path (302, Range 206,
# the right bytes); dub playlists rewritten and segments served; subtitles
# ordered (Thai AI, English, rest) and the AI file served; no shared token,
# no Webtor file key in any body or header; revoking A stops A's manifest
# and A's playback link while B's still plays; unknown and revoked codes
# answer the same (also typed in capitals); the standard Stremio app's
# requests (code in capitals, trailing slash, CORS on a simple GET,
# OPTIONS refused) and the page's Stremio section; the rate limit; each backend down, the others answer;
# no code or token in nginx's log or the journal; the gateway only for root
# and the service; state.json 0600 without codes. WebDAV (/webdav/ on the
# short host, a stub of Webtor's vault tree): no/wrong credentials and
# other accounts' names 401 with a Basic challenge; a person's password
# made on the setup page (shown once, never stored) lists the vault
# (PROPFIND), a file's 307 is followed by nginx with Range (206, the right
# bytes, no Location reaching the player), a 307 elsewhere or with dot
# segments refused; every writing method 403 before Webtor; traversal
# refused; Webtor's error pages replaced; rclone lists and reads a range
# and cannot write; a new password stops the old one, off and an admin's
# revoke stop it; the WebDAV rate limit; the token reaches no answer.
# Not covered: real Webtor, subtitle-ai and dubd (their own tests), TLS
# and ACME, the Mullvad tunnel (`tunnel` off), Nuvio itself.
{ pkgs }:
let
  inherit (pkgs) lib;
  stubs = import ../lan-front/test-stubs.nix { inherit pkgs; };
  host = "tv.example";
  webtorHost = "webtor.example";
  publicPort = 8443;
  shortPort = 3332;
  stubOptions =
    { lib, ... }:
    {
      options = {
        clan.core.vars.generators = lib.mkOption {
          type = lib.types.attrsOf (
            lib.types.submodule (
              { name, ... }:
              let
                generator = name;
              in
              {
                freeformType = lib.types.attrsOf lib.types.anything;
                options.files = lib.mkOption {
                  default = { };
                  type = lib.types.attrsOf (
                    lib.types.submodule (
                      { name, ... }:
                      {
                        freeformType = lib.types.attrsOf lib.types.anything;
                        options.path = lib.mkOption {
                          type = lib.types.str;
                          default = "/run/test-vars/${generator}/${name}";
                        };
                      }
                    )
                  );
                };
              }
            )
          );
        };
        hyper.lanFront.sites = lib.mkOption { type = lib.types.anything; };
        hyper.mullvadEgress = lib.mkOption {
          type = lib.types.anything;
          default = { };
        };
        hyper.porkbunRecords.records = lib.mkOption {
          type = lib.types.anything;
          default = { };
        };
        hyper.webtor = {
          enable = lib.mkOption { default = true; };
          publicHost = lib.mkOption { default = webtorHost; };
          backendPort = lib.mkOption { default = 3341; };
        };
        hyper.subtitleAi = {
          enable = lib.mkOption { default = true; };
          publicHost = lib.mkOption { default = "subs.example"; };
          backendPort = lib.mkOption { default = 3347; };
        };
        hyper.dubbing.enable = lib.mkOption { default = true; };
      };
    };
  # the shared tokens as their generators make them (../webtor,
  # ../subtitle-ai, ../dubbing), and the key from ./default.nix's
  gens = {
    webtor-stremio = "uuidgen -r | tr -d '\\n' > $out/token";
    dubbing-addon = "uuidgen -r | tr -d '\\n' > $out/token";
    subtitle-ai-addon = "openssl rand -hex 24 | tr -d '\\n' > $out/token";
    webtor-webdav = "uuidgen -r | tr -d '\\n' > $out/token";
  };
in
pkgs.testers.runNixOSTest {
  name = "nuvio-addon";
  globalTimeout = 900;
  nodes.som =
    { config, ... }:
    let
      site = config.hyper.lanFront.sites.webtor;
      vhosts = import ../lan-front/vhosts.nix { inherit lib; } {
        name = "webtor";
        port = 3360;
        locations = site.locations // {
          "/".return = "200 webtor-app";
        };
        # Webtor's LAN port serves no UI (../webtor/front.nix)
        lanLocations."/".return = "403";
        hostNames = [ "som.lan" ];
        public = stubs.public {
          host = webtorHost;
          port = publicPort;
        };
      };
    in
    {
      imports = [
        stubOptions
        ./default.nix
        ../../../hyperhermes/modules/exposure.nix
      ];
      virtualisation.memorySize = 1536;
      hyper.nuvioAddon = {
        enable = true;
        inherit host;
        localPort = shortPort;
        tunnel = false;
        cinemetaUrl = "http://127.0.0.1:3380/cinemeta";
        opensubtitlesUrl = "http://127.0.0.1:3380/os";
        # a name under an allowed domain that resolves to loopback: refused
        redirectDomains = [
          "strem.io"
          "private.example"
        ];
      };
      networking.hosts."127.0.0.1" = [
        "cinemeta-catalogs.private.example"
        host
      ];
      systemd.services.test-vars = {
        wantedBy = [ "multi-user.target" ];
        before = [
          "nuvio-addon.service"
          "stub-backends.service"
        ];
        requiredBy = [
          "nuvio-addon.service"
          "stub-backends.service"
        ];
        path = [
          pkgs.util-linux
          pkgs.openssl
          pkgs.coreutils
        ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          set -eu
          install -d -m 0755 /run/test-vars
          ${lib.concatStrings (
            lib.mapAttrsToList (n: s: ''
              out=$(mktemp -d)
              export out
              (
              ${s}
              )
              chmod 0755 "$out"; chmod 0600 "$out"/*; mv "$out" /run/test-vars/${n}
            '') (gens // { nuvio-addon-key = config.clan.core.vars.generators.nuvio-addon-key.script; })
          )}
          # the stub backends run as root and read the tokens too
        '';
      };
      systemd.services.stub-backends = {
        wantedBy = [ "multi-user.target" ];
        before = [ "nginx.service" ];
        serviceConfig.ExecStart = "${lib.getExe pkgs.python3} ${./test-stub.py}";
      };
      services.hyperhermes.exposure = {
        enable = true;
        fetchMetadataGate.virtualHosts = [ "webtor-public" ];
      };
      services.nginx = {
        enable = true;
        appendHttpConfig = vhosts.httpConfig;
        virtualHosts = vhosts.virtualHosts;
      };
      systemd.services.stub-oauth2 = (stubs.services { backendPort = 1; }).stub-oauth2;
      networking.firewall.enable = true;
      users.users.probe = {
        isNormalUser = true;
        uid = 1500;
      };
      environment.systemPackages = [
        pkgs.curl
        pkgs.jq
        pkgs.rclone
      ];
    };

  testScript = ''
    import json, re, time
    som.wait_for_unit("test-vars.service")
    som.wait_for_unit("stub-backends.service")
    som.wait_for_unit("nginx.service")
    som.wait_for_unit("nuvio-addon.socket")
    som.wait_for_unit("nuvio-addon-page.socket")
    som.wait_for_open_port(3341)
    som.wait_for_open_port(${toString shortPort})

    toks = {n: som.succeed(f"cat /run/test-vars/{n}/token").strip() for n in ["webtor-stremio", "subtitle-ai-addon", "dubbing-addon", "webtor-webdav"]}
    secrets = list(toks.values()) + ["fffffff0-0000-4000-8000-000000000001", "eyJfile.eyJtoken.sig"]
    assert all(len(t) >= 32 for t in toks.values())

    pub = "http://127.0.0.1:${toString publicPort}"
    ph = "-H 'Host: ${webtorHost}'"
    short = "http://127.0.0.1:${toString shortPort}"
    sh = "-H 'Host: ${host}'"
    seen = []

    def req(url, args="", host=sh):
        """status, headers (lower-case keys), body; every answer is kept for the leak check."""
        out = som.succeed(f"curl -s -D /tmp/h -o /tmp/b -w '%{{http_code}}' {host} {args} '{url}' || true").strip()
        hdr = som.succeed("cat /tmp/h")
        body = som.succeed("base64 -w0 /tmp/b")
        import base64
        body = base64.b64decode(body)
        seen.append(hdr + body.decode("latin-1"))
        h = {}
        for line in hdr.splitlines()[1:]:
            if ":" in line:
                k, v = line.split(":", 1)
                h[k.strip().lower()] = v.strip()
        return int(out or 0), h, body

    def must(m):
        assert m is not None
        return m

    def local(u):
        return u.replace("https://${host}", short)

    def cookie(user):
        return f"-H 'Cookie: _stub_session=ok; _stub_user={user}'"

    def page(user):
        st, h, b = req(f"{pub}/setup/", cookie(user), ph)
        assert st == 200, (user, st)
        t = b.decode()
        link = must(re.search(r"https://${host}/([a-z0-9]{12})", t)).group(0)
        csrf = must(re.search(r'name=csrf value="([0-9a-f]{64})"', t)).group(1)
        return t, h, link, csrf

    def post(user, path, data, extra=""):
        return req(f"{pub}{path}", f"{cookie(user)} -X POST -H 'Content-Type: application/x-www-form-urlencoded' --data '{data}' {extra}", ph)[0]

    with subtest("setup page: behind pocket-id, per account"):
        st, h, _ = req(f"{pub}/setup/", "", ph)
        assert st == 307 and h["location"].startswith("https://${webtorHost}/oauth2/start"), (st, h)
        st, _, _ = req(f"{pub}/setup", "", ph)
        assert st in (301, 307), st
        a_page, a_h, A, a_csrf = page("philon")
        assert "<svg" in a_page and "stremio://${host}/" in a_page and "Accounts (admin)" not in a_page
        assert a_h["cache-control"] == "private, no-store" and a_h["referrer-policy"] == "no-referrer", a_h
        assert "default-src 'none'" in a_h["content-security-policy"]
        _, _, A2, _ = page("philon")
        assert A == A2, "the same account keeps its link"
        _, _, B, b_csrf = page("wolfgang")
        d_page, _, D, d_csrf = page("dave")
        assert len({A, B, D}) == 3, "every account its own link"
        assert "Accounts (admin)" in d_page and "philon" in d_page and "wolfgang" in d_page
        # LAN port: no page
        assert req("http://127.0.0.1:3360/setup/", "", "-H 'Host: som.lan'")[0] == 403
        # a forged account header from the client is never believed
        st, _, _ = req(f"{pub}/setup/", "-H 'X-Nuvio-Account: dave' -H 'Cookie: _stub_session=ok'", ph)
        assert st == 403, st

    with subtest("short link: one manifest with everything"):
        st, h, b = req(f"{local(A)}/manifest.json")
        assert st == 200, st
        m = json.loads(b)
        assert {r["name"] for r in m["resources"]} == {"catalog", "meta", "stream", "subtitles"}, m
        ids = [c["id"] for c in m["catalogs"]]
        assert ids[0] == "webtor-vault" and "cinemeta.top" in ids, ids
        assert any(e["name"] == "search" for c in m["catalogs"] if c["id"] == "cinemeta.top" for e in c.get("extra", []))
        assert h["referrer-policy"] == "no-referrer"
        # a browser at the bare link (a scanned QR): the open page
        st, h, b = req(local(A))
        assert st == 200 and b"stremio://${host}/" in b

    with subtest("standard Stremio: capitals, trailing slash, CORS, setup section"):
        code = A.rsplit("/", 1)[1]
        up = f"{short}/{code.upper()}"
        st, h, b = req(f"{up}/manifest.json")
        assert st == 200 and json.loads(b)["id"] and h["access-control-allow-origin"] == "*", (st, h)
        st, _, b = req(f"{up}/catalog/movie/webtor-vault.json")
        assert st == 200 and json.loads(b)["metas"], st
        # URLs handed out stay on the lower-case code
        st, _, b = req(f"{up}/stream/movie/tt0000001.json")
        assert st == 200 and code.upper().encode() not in b, b[:200]
        assert json.loads(b)["streams"] and all(x["url"].startswith(A + "/") for x in json.loads(b)["streams"]), b[:300]
        assert req(f"{local(A)}/manifest.json/")[0] == 200
        # web.stremio.com fetches add-ons as simple GETs (no preflight):
        # the Origin gets the wildcard, OPTIONS stays refused
        st, h, _ = req(f"{local(A)}/manifest.json", "-H 'Origin: https://web.stremio.com'")
        assert st == 200 and h["access-control-allow-origin"] == "*"
        assert req(f"{local(A)}/manifest.json", "-X OPTIONS -H 'Origin: https://web.stremio.com' -H 'Access-Control-Request-Method: GET'")[0] == 403
        # an unknown code in capitals: the same 404 as before
        assert req(f"{short}/ABCDEFGHJKMN/manifest.json")[0] == 404
        assert req(f"{short}/{code.upper().replace(code[0].upper(), 'O', 1)}/manifest.json")[0] == 404
        t = a_page
        assert "Stremio (Samsung, LG, Hisense or any TV with Stremio)" in t
        assert f"{A}/manifest.json" in t and "Install in Stremio" in t and "Copy address" in t

    with subtest("catalogs and meta"):
        st, _, b = req(f"{local(A)}/catalog/movie/webtor-vault.json")
        assert st == 200 and json.loads(b)["metas"][0]["id"] == "tt0000001"
        st, _, b = req(f"{local(A)}/catalog/movie/cinemeta.top/search=some%20film.json")
        assert st == 200 and json.loads(b)["metas"], b
        st, _, b = req(f"{local(A)}/meta/movie/tt0000001.json")
        assert json.loads(b)["meta"]["name"] == "Some Film"
        st, _, b = req(f"{local(A)}/meta/movie/wtv:{'a' * 40}.json")
        assert json.loads(b)["meta"]["name"] == "Vault only"
        assert req(f"{local(A)}/catalog/movie/../../x.json")[0] in (400, 404)
        assert req(f"{local(A)}/catalog/movie/%2e%2e.json")[0] == 400

    with subtest("Cinemeta's redirects: followed on its origin and allowed hosts only"):
        st, _, b = req(f"{local(A)}/catalog/movie/cinemeta.year/genre=Drama.json")
        assert st == 200 and [x["name"] for x in json.loads(b)["metas"]] == ["Redirected Film"], (st, b[:300])
        for g in ["Loopback", "Literal", "Foreign", "Private", "Plain", "Loop"]:
            st, _, b = req(f"{local(A)}/catalog/movie/cinemeta.year/genre={g}.json")
            assert st == 200 and json.loads(b)["metas"] == [], (g, st, b[:300])
        reqs = som.succeed("cat /run/stub-requests")
        assert "stub-ssrf" not in reqs, reqs[-2000:]
        assert reqs.count("/cinemeta/catalog/movie/year/genre=Loop.json") == 4, "three redirects at most"
        som.succeed("journalctl -u nuvio-addon -o cat | grep -q 'backend cinemeta: HTTP 307 to a refused location'")
        som.succeed("journalctl -u nuvio-addon -o cat | grep -q 'cinemeta-catalogs.private.example resolves to no public address'")

    with subtest("streams: merged, per person, no shared token"):
        st, _, b = req(f"{local(A)}/stream/movie/tt0000001.json")
        s = json.loads(b)["streams"]
        names = [x["name"] for x in s]
        assert names == ["Webtor vault", "[WT] bitmagnet 1080p", "Thai dub (AI)"], names
        assert all(x["url"].startswith(A + "/") for x in s), s
        play = local(s[0]["url"])
        dub_master = local(s[2]["url"])

    with subtest("playback through the person's path, with Range"):
        st, h, _ = req(play)
        assert st == 302, st
        file_a = local(h["location"])
        assert file_a.startswith(local(A) + "/f/") and file_a.endswith("/film.mkv"), file_a
        st, h, b = req(file_a, "-H 'Range: bytes=256-511'")
        assert st == 206 and h["content-range"] == "bytes 256-511/1048576" and b == bytes(range(256)), (st, h)
        st, _, b = req(file_a)
        assert st == 200 and len(b) == 1048576
        # B's own link
        st, _, b = req(f"{local(B)}/stream/movie/tt0000001.json")
        st, h, _ = req(local(json.loads(b)["streams"][0]["url"]))
        file_b = local(h["location"])
        # the streamed paths keep the lower-case code (nginx codeRe, /auth)
        up_a = A.rsplit("/", 1)[1]
        assert req(file_a.replace("/" + up_a + "/", "/" + up_a.upper() + "/", 1))[0] == 404
        # A's sealed link under B's code: refused
        assert req(file_a.replace(local(A), local(B)))[0] == 404
        # a forged blob: refused
        assert req(re.sub(r"/f/[^/]+/", "/f/" + "A" * 80 + "/", file_a))[0] == 404

    with subtest("dubs: playlists per person, segments served"):
        st, _, b = req(dub_master)
        assert st == 200, st
        t = b.decode()
        assert A + "/d/7/video.m3u8" in t and A + "/d/7/dub.m3u8" in t, t
        st, _, b = req(f"{local(A)}/d/7/video.m3u8")
        seg = must(re.search(r"^(https://\S+/v-1\.m4s)$", b.decode(), re.M)).group(1)
        st, _, b = req(local(seg))
        assert st == 200 and b.startswith(b"SEGMENT"), (st, b[:40])

    with subtest("subtitles: Thai (AI), English, the rest"):
        st, _, b = req(f"{local(A)}/subtitles/movie/tt0000001/filename=x.mkv.json")
        subs = json.loads(b)["subtitles"]
        assert [x["lang"] for x in subs] == ["tha", "eng", "eng", "ger"], subs
        assert subs[0]["url"].startswith(A + "/sub/")
        st, _, b = req(local(subs[0]["url"]))
        assert st == 200 and "สวัสดี" in b.decode()

    with subtest("one backend down: the others answer"):
        for name, path, check in [
            ("webtor", "stream/movie/tt0000001.json", lambda d: [x["name"] for x in d["streams"]] == ["Thai dub (AI)"]),
            ("dub", "stream/movie/tt0000001.json", lambda d: len(d["streams"]) == 2),
            ("subs", "subtitles/movie/tt0000001.json", lambda d: [x["lang"] for x in d["subtitles"]] == ["eng", "ger"]),
            ("os", "subtitles/movie/tt0000001.json", lambda d: [x["lang"] for x in d["subtitles"]] == ["tha", "eng"]),
            ("cinemeta", "catalog/movie/webtor-vault.json", lambda d: len(d["metas"]) == 1),
        ]:
            som.succeed(f"touch /run/stub-down/{name}")
            t0 = time.time()
            st, _, b = req(f"{local(A)}/{path}")
            som.succeed(f"rm /run/stub-down/{name}")
            assert st == 200 and check(json.loads(b)), (name, st, b[:300])
            assert time.time() - t0 < 10, (name, time.time() - t0)

    with subtest("revoke A: A's address and playback stop, B's still play"):
        assert post("philon", "/setup/admin", f"csrf={a_csrf}&account=wolfgang&action=revoke") == 403, "admins only"
        assert post("dave", "/setup/admin", "csrf=bad&account=philon&action=revoke") == 403, "csrf"
        assert post("dave", "/setup/admin", f"csrf={d_csrf}&account=philon&action=revoke", "-H 'Origin: https://evil.example'") == 403
        assert post("dave", "/setup/admin", f"csrf={d_csrf}&account=philon&action=revoke") == 303
        assert req(f"{local(A)}/manifest.json")[0] == 404
        assert req(file_a, "-H 'Range: bytes=0-9'")[0] == 404
        assert req(dub_master)[0] == 404
        st, _, _ = req(file_b, "-H 'Range: bytes=0-9'")
        assert st == 206, st
        assert req(f"{local(B)}/manifest.json")[0] == 200
        t, _, _, _ = page("dave")
        assert "revoked" in t
        t = req(f"{pub}/setup/", cookie("philon"), ph)[2].decode()
        assert "switched off" in t and not re.search(r"https://${host}/[a-z0-9]{12}", t)

    with subtest("unknown and revoked codes answer the same"):
        unknown = f"{short}/abcdefghjkmn"
        for p in ["/manifest.json", "/stream/movie/tt0000001.json", "", "/f/" + "A" * 60 + "/film.mkv", "/d/7/video/v-1.m4s"]:
            r1, r2 = req(local(A) + p), req(unknown + p)
            assert r1[0] == r2[0] == 404 and r1[2] == r2[2], (p, r1[0], r2[0], r1[2], r2[2])
            assert r1[1].get("content-type") == r2[1].get("content-type"), p

    with subtest("restore gives a new address; reset by the person"):
        assert post("dave", "/setup/admin", f"csrf={d_csrf}&account=philon&action=restore") == 303
        _, _, A3, a_csrf = page("philon")
        assert A3 not in (A, B, D) and req(f"{local(A)}/manifest.json")[0] == 404
        assert req(f"{local(A3)}/manifest.json")[0] == 200
        assert post("wolfgang", "/setup/reset", f"csrf={b_csrf}") == 303
        _, _, B2, _ = page("wolfgang")
        assert B2 != B and req(f"{local(B)}/manifest.json")[0] == 404 and req(file_b)[0] == 404
        assert req(f"{local(A3)}/manifest.json")[0] == 200 and req(f"{local(D)}/manifest.json")[0] == 200

    with subtest("WebDAV: the vault per person, read-only, Basic over the short host"):
        dav = f"{short}/webdav"
        st, h, _ = req(f"{dav}/", "-X PROPFIND -H 'Depth: 1'")
        assert st == 401 and h["www-authenticate"].startswith("Basic realm="), (st, h)
        # nobody has a WebDAV login yet: the right account name with any password fails
        assert req(f"{dav}/", "-X PROPFIND -u dave:abcdefghjkmnpqrstuvw")[0] == 401
        c_page, _, C, c_csrf = page("chris")
        assert "Make a WebDAV password" in c_page and "https://${host}/webdav/" in c_page
        st, _, b = req(f"{pub}/setup/dav", f"{cookie('chris')} -X POST -H 'Content-Type: application/x-www-form-urlencoded' --data 'csrf={c_csrf}&action=new'", ph)
        assert st == 200, st
        pw = must(re.search(r"<code id=davpw>([a-z0-9]{20})</code>", b.decode())).group(1)
        dav_pws = [pw]
        assert pw not in page("chris")[0], "shown once"
        assert pw not in som.succeed("cat /var/lib/nuvio-addon/state.json")
        assert post("chris", "/setup/dav", "csrf=bad&action=new") == 403, "csrf"
        # a reload of the answer (the old form's token) makes no second password
        assert post("chris", "/setup/dav", f"csrf={c_csrf}&action=new") == 403, "stale csrf"
        c_csrf = page("chris")[3]
        good = f"-u chris:{pw}"
        # wrong password, another account's name, no password: 401
        wrong = pw[:-1] + ("a" if pw[-1] != "a" else "b")
        for bad in [f"-u chris:{wrong}", f"-u dave:{pw}", "-u chris:", f"-u Chris:{pw}x"]:
            st, h, _ = req(f"{dav}/", f"-X PROPFIND {bad}")
            assert st == 401 and "www-authenticate" in h, (bad, st)
        st, h, b = req(f"{dav}/", f"-X PROPFIND -H 'Depth: 1' {good}")
        assert st == 207 and b"<href>/webdav/Some%20Film/</href>" in b, (st, b[:300])
        assert h.get("cache-control") is None or "no-store" in h.get("cache-control", ""), h
        # the user name is case-insensitive (TV keyboards capitalise)
        assert req(f"{dav}/", f"-X PROPFIND -u Chris:{pw}")[0] == 207
        st, _, b = req(f"{dav}/Some%20Film/", f"-X PROPFIND -H 'Depth: 1' {good}")
        assert st == 207 and b"<getcontentlength>1048576</getcontentlength>" in b, b[:400]
        # a file: Webtor's 307 followed by nginx, Range passes, no Location to the player
        st, h, b = req(f"{dav}/Some%20Film/film.mkv", f"-H 'Range: bytes=256-511' {good}")
        assert st == 206 and h["content-range"] == "bytes 256-511/1048576" and b == bytes(range(256)), (st, h)
        assert "location" not in h, h
        st, h, b = req(f"{dav}/Some%20Film/film.mkv", f"-H 'Range: bytes=1048000-' {good}")
        assert st == 206 and len(b) == 576, (st, len(b))
        st, h, b = req(f"{dav}/Some%20Film/film.mkv", good)
        assert st == 200 and len(b) == 1048576
        st, h, b = req(f"{dav}/Some%20Film/film.mkv", f"-I {good}")
        assert st == 200, st
        # Webtor's Authorization never reaches Webtor
        assert "auth=None" in som.succeed("cat /run/stub-dav") and "Basic" not in som.succeed("cat /run/stub-dav")
        # a 307 elsewhere, or one with dot segments: refused, not followed
        assert req(f"{dav}/Some%20Film/evil.mkv", good)[0] == 502
        assert req(f"{dav}/Some%20Film/up.mkv", good)[0] == 502
        assert f"/token/{toks['webtor-webdav']}/x" not in som.succeed("cat /run/stub-requests")
        # Webtor's HTML 404 (echoing its URL with the token) replaced by a plain one
        st, _, b = req(f"{dav}/nothing/", f"-X PROPFIND {good}")
        assert st == 404 and b == b"not found\n", (st, b)
        # read-only: every writing method refused before Webtor
        for m in ["PUT", "DELETE", "MKCOL", "MOVE", "COPY", "PROPPATCH", "POST", "LOCK"]:
            st, _, _ = req(f"{dav}/Some%20Film/film.mkv", f"-X {m} -H 'Destination: {dav}/x' --data x {good}")
            assert st == 403, (m, st)
        assert "WRITE" not in som.succeed("cat /run/stub-requests")
        # no traversal: encoded dots/slashes, dot segments
        for p in ["/%2e%2e/%2e%2e/token/x", "/Some%20Film%2ffilm.mkv", "/../manifest.json"]:
            st = req(f"{dav}{p}", f"-X PROPFIND --path-as-is {good}")[0]
            # (/../manifest.json normalises out of /webdav/: the add-on's 403 to PROPFIND)
            assert st in (400, 403, 404), (p, st)
        assert req(f"{dav}/", f"-X OPTIONS {good}")[0] == 200
        # a real client: rclone lists and reads a range
        obs = som.succeed(f"rclone obscure '{pw}'").strip()
        rc = f"rclone --config /dev/null --webdav-url http://${host}:${toString shortPort}/webdav/ --webdav-user chris --webdav-pass '{obs}'"
        out = som.succeed(f"{rc} lsf -R :webdav:")
        assert "Some Film/film.mkv" in out, out
        som.succeed(f"{rc} cat --offset 1000 --count 24 ':webdav:Some Film/film.mkv' > /tmp/rc")
        assert som.succeed("od -An -tu1 /tmp/rc").split() == [str((1000 + i) % 256) for i in range(24)]
        som.fail(f"{rc} mkdir :webdav:new")
        som.fail(f"echo x | {rc} rcat ':webdav:Some Film/x.txt'")
        # another person without a WebDAV login: nothing; Chris's own password is his alone
        assert req(f"{dav}/", f"-X PROPFIND -u philon:{pw}")[0] == 401
        # a new password: the old one stops; off: everything stops
        st, _, b = req(f"{pub}/setup/dav", f"{cookie('chris')} -X POST -H 'Content-Type: application/x-www-form-urlencoded' --data 'csrf={c_csrf}&action=new'", ph)
        pw2 = must(re.search(r"<code id=davpw>([a-z0-9]{20})</code>", b.decode())).group(1)
        dav_pws.append(pw2)
        assert pw2 != pw and req(f"{dav}/", f"-X PROPFIND {good}")[0] == 401
        assert req(f"{dav}/", f"-X PROPFIND -u chris:{pw2}")[0] == 207
        # /webdav without the slash is the root too
        assert req(f"{short}/webdav", f"-X PROPFIND -H 'Depth: 1' -u chris:{pw2}")[0] == 207
        c_csrf = page("chris")[3]
        assert post("chris", "/setup/dav", f"csrf={c_csrf}&action=off") == 303
        c_csrf = page("chris")[3]
        assert req(f"{dav}/", f"-X PROPFIND -u chris:{pw2}")[0] == 401
        # the admin's revoke drops it too
        st, _, b = req(f"{pub}/setup/dav", f"{cookie('chris')} -X POST -H 'Content-Type: application/x-www-form-urlencoded' --data 'csrf={c_csrf}&action=new'", ph)
        pw3 = must(re.search(r"<code id=davpw>([a-z0-9]{20})</code>", b.decode())).group(1)
        dav_pws.append(pw3)
        assert req(f"{dav}/", f"-X PROPFIND -u chris:{pw3}")[0] == 207
        d_page, _, _, d_csrf = page("dave")
        assert "on, used" in d_page
        assert post("dave", "/setup/admin", f"csrf={d_csrf}&account=chris&action=revoke") == 303
        assert req(f"{dav}/", f"-X PROPFIND -u chris:{pw3}")[0] == 401
        assert req(f"{dav}/Some%20Film/film.mkv", f"-H 'Range: bytes=0-9' -u chris:{pw3}")[0] == 401
        # the internal auth route is not reachable from outside
        assert req(f"{short}/dav-auth", good)[0] == 404
        # the WebDAV rate limit
        out = som.succeed(f"seq 400 | xargs -P 40 -I{{}} curl -s -o /dev/null -w '%{{http_code}}\\n' {sh} -X PROPFIND -u chris:x '{dav}/'")
        assert "429" in out, out[:200]

    with subtest("rate limit"):
        out = som.succeed(f"seq 200 | xargs -P 20 -I{{}} curl -s -o /dev/null -w '%{{http_code}}\\n' {sh} '{short}/zzzzzzzzzzzz/manifest.json'")
        assert "429" in out, out[:200]

    with subtest("the gateway: root and the service only"):
        som.succeed("curl -s -o /dev/null http://127.0.0.1:3349/")
        som.fail("su probe -s /bin/sh -c 'curl -s --max-time 3 http://127.0.0.1:3349/'")
        som.succeed("su probe -s /bin/sh -c 'curl -s -o /dev/null --max-time 3 -H \"Host: ${host}\" -w %{http_code} " + short + "/apk | grep -q 302'")

    with subtest("no shared token or file key in any answer"):
        for i, text in enumerate(seen):
            for t in secrets:
                assert t not in text, (i, text[:300])

    with subtest("no code or token in logs, state file 0600 without codes"):
        logs = som.succeed("cat /var/log/nginx/*.log 2>/dev/null; journalctl -o cat --no-pager")
        codes = [u.rsplit("/", 1)[1] for u in (A, B, D, A3, B2, C)]
        for t in secrets + codes + dav_pws:
            assert t not in logs, t
        assert som.succeed("stat -c %a /var/lib/nuvio-addon/state.json").strip() == "600"
        state = som.succeed("cat /var/lib/nuvio-addon/state.json")
        for c in codes + dav_pws:
            assert c not in state

    with subtest("the tokens are in no generated file"):
        files = set(som.succeed(
            "for u in nginx nuvio-addon nuvio-addon.socket nuvio-addon-page.socket; do systemctl cat $u; done"
            " | grep -oE '/nix/store/[a-z0-9]{32}-[A-Za-z0-9+._=-]+' | sort -u"
        ).split())
        files.add(som.succeed("readlink -f /etc/nginx/nginx.conf || true").strip())
        files = sorted(f for f in files if f and "glibc-locales" not in f)
        assert any("nuvio-addon.json" in f for f in files), files
        for t in secrets[:4]:
            som.succeed(f"! grep -rlF -- '{t}' {' '.join(files)}")
  '';
}
