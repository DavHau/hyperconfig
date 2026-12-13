# The native Comet (./native.nix, `hyper.comet.native`) in a VM
# (checks.x86_64-linux.comet-native), at parity with ./test.nix (the
# container's): ./default.nix with som's shape, Comet built from source
# (../../../pkgs/comet), the add-on token made by the comet-addon
# generator's script, a stub bitmagnet answering Torznab on 127.0.0.1:3335,
# behind ./front.nix in ../lan-front's vhosts. mullvad-egress and lan-front
# are stubbed as options; their effect on Comet is rendered here from what
# ./default.nix declares (hyper.mullvadEgress.tunnelOnly.comet: the unit's
# cgroup address filter and the uid's loopback chain, as
# ../mullvad-egress/egress.nix renders them on som), plus the real
# comet-egress table. No internet: Memento's metadata (Cinemeta/IMDb on
# som, through Mullvad) is put into Comet's cache first.
# Covered: /health on the native listener through the cgroup filter (the
# container test's "pasta's forward" subtest: nginx and clients reach the
# loopback listener from 127.0.0.1); the manifest under the token (and
# with a config segment); a stream request returns the stub's torrents as
# infoHash streams with DHT sources and no URL; Comet asked the stub with
# imdbid; wrong token 404; configure page, admin dashboard, Kodi, Torznab,
# playback and docs routes 403 at the front; traversal 400; the add-on
# rate limit 429; state: comet.db at the container's path (`home`/data,
# owned by uid comet) keeps its rows across a restart and is served from
# (the container's own file is the same Comet version's schema; not
# replayed here); uid comet
# reaches nothing on loopback but bitmagnet and its own port; only comet
# answers on the backend port (another uid's listener, bound while the
# unit is down, gets no handshake) and only root/nginx/comet dial it.
# Not covered (live only): the Mullvad tunnel, real bitmagnet, som's
# directPrefixes in the cgroup filter, mullvad-egress/dns.nix's resolver
# confinement on this unit (the same combination runs for webtor-native).
{ pkgs }:
let
  inherit (pkgs) lib;
  port = 3344;
  backendPort = 3345;
  bitmagnetPort = 3335;
  torznab = pkgs.writeText "stub-torznab.py" ''
    import http.server, sys, urllib.parse
    LOG = "/tmp/torznab.log"
    ITEMS = [
        ("Memento.2000.1080p.BluRay.x264-GRP", "ea69e4ca8642766ba3bfa2b0267e2cc53777afb2", 1717986918, 461),
        ("Memento.2000.2160p.UHD.BluRay.x265-GRP", "b57c4419b53078854a30d70a475c3613b05f3078", 62183204826, 50),
    ]
    def item(t, h, size, seeders):
        return (f"<item><title>{t}</title><guid>{h}</guid><size>{size}</size>"
                f'<torznab:attr name="infohash" value="{h}"/>'
                f'<torznab:attr name="size" value="{size}"/>'
                f'<torznab:attr name="seeders" value="{seeders}"/></item>')
    class H(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            u = urllib.parse.urlparse(self.path)
            q = urllib.parse.parse_qs(u.query)
            with open(LOG, "a") as f:
                f.write(self.path + "\n")
            items = ""
            if u.path == "/torznab/api" and q.get("imdbid") == ["tt0209144"] and q.get("offset", ["0"]) == ["0"]:
                items = "".join(item(*i) for i in ITEMS)
            body = ('<?xml version="1.0" encoding="UTF-8"?>'
                    '<rss version="2.0" xmlns:torznab="http://torznab.com/schemas/2015/feed"><channel>'
                    + items + "</channel></rss>").encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/rss+xml")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
    http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
  '';
  seed = pkgs.writeText "seed.py" ''
    import sqlite3, time
    c = sqlite3.connect("/var/lib/comet/data/comet.db")
    now = time.time()
    c.execute(
        "INSERT OR REPLACE INTO media_metadata_cache (media_id, title, year, year_end, aliases_json, metadata_updated_at, aliases_updated_at) VALUES (?,?,?,?,?,?,?)",
        ("imdb:tt0209144", "Memento", 2000, None, "{}", now, now),
    )
    c.commit()
    print(c.execute("SELECT media_id, title FROM media_metadata_cache").fetchall())
  '';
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
        hyper.mullvadEgress = {
          users = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
          };
          dns.services = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
          };
          dns.address = lib.mkOption { default = "127.0.0.153"; };
          tunnelOnly = lib.mkOption {
            type = lib.types.attrsOf (lib.types.listOf lib.types.str);
            default = { };
          };
          tunnels = lib.mkOption {
            type = lib.types.anything;
            default.default.interface = "wg-mullvad";
          };
        };
        hyper.lanFront.sites = lib.mkOption { type = lib.types.anything; };
      };
    };
in
pkgs.testers.runNixOSTest {
  name = "comet-native";
  globalTimeout = 900;
  nodes.som =
    { config, ... }:
    let
      cfg = config.hyper.comet;
      egress = config.hyper.mullvadEgress;
      front = import ./front.nix { inherit lib; } {
        backend = "127.0.0.1:${toString cfg.backendPort}";
      };
      vhosts = import ../lan-front/vhosts.nix { inherit lib; } {
        name = "comet";
        inherit (cfg) port;
        inherit (front) locations;
        hostNames = [
          "som.lan"
          "127.0.0.1"
        ];
      };
      uid = toString config.users.users.comet.uid;
      gen = config.clan.core.vars.generators.comet-addon;
      listeners = egress.tunnelOnly.comet;
    in
    {
      imports = [
        stubOptions
        ./default.nix
        ../../../hyperhermes/modules/exposure.nix
      ];
      disabledModules = [ ../lan-front ];
      virtualisation.memorySize = 3072;
      virtualisation.diskSize = 4096;
      hyper.comet = {
        enable = true;
        native = true;
        inherit bitmagnetPort;
      };
      # what som's mullvad-egress renders for tunnelOnly.comet
      # (../mullvad-egress/egress.nix: the cgroup filter, the uid's chain;
      # ../mullvad-egress/dns.nix adds the resolver's address)
      systemd.services.comet.serviceConfig = {
        IPAddressDeny = [
          "10.0.0.0/8"
          "100.64.0.0/10"
          "127.0.0.0/8"
          "169.254.0.0/16"
          "172.16.0.0/12"
          "192.168.0.0/16"
          "224.0.0.0/4"
          "255.255.255.255"
          "::1/128"
          "fc00::/7"
          "fe80::/10"
          "ff00::/8"
          "200::/7"
        ];
        IPAddressAllow = lib.unique (map (l: lib.head (lib.splitString ":" l)) listeners) ++ [ egress.dns.address ];
      };
      networking.nftables.tables.mullvad-egress-loopback = {
        family = "inet";
        content = ''
          chain output {
            type filter hook output priority filter; policy accept;
            oifname "lo" meta skuid ${uid} jump uid_${uid}
          }
          chain uid_${uid} {
            ct state established,related accept
            ip daddr . meta l4proto . th dport { ${
              lib.concatStringsSep ", " (
                map (
                  l:
                  let
                    p = lib.splitString ":" l;
                  in
                  "${lib.head p} . tcp . ${lib.last p}"
                ) listeners
              )
            }, ${egress.dns.address} . tcp . 53, ${egress.dns.address} . udp . 53 } accept
            counter drop
          }
        '';
      };
      # the default tunnel's interface, so comet-egress loads
      systemd.network.enable = true;
      networking.useNetworkd = true;
      systemd.network.netdevs."10-wg-mullvad".netdevConfig = {
        Name = "wg-mullvad";
        Kind = "dummy";
      };
      networking.firewall.enable = false;
      # a LAN gateway that is not this host, for the leak probe
      networking.defaultGateway = {
        address = "192.168.1.254";
        interface = "eth1";
      };
      # the comet-addon var, made by its generator's script
      systemd.services.test-vars = {
        wantedBy = [ "multi-user.target" ];
        before = [ "comet.service" ];
        requiredBy = [ "comet.service" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          set -eu
          if [ ! -d /run/test-vars/comet-addon ]; then
            out=$(mktemp -d)
            (export out; PATH=${lib.makeBinPath gen.runtimeInputs}:$PATH; ${pkgs.writeShellScript "gen" gen.script})
            chown ${gen.files.env.owner} "$out"/env
            chmod 0755 "$out"
            install -d -m 0755 /run/test-vars
            mv "$out" /run/test-vars/comet-addon
          fi
        '';
      };
      services.hyperhermes.exposure = {
        enable = true;
        fetchMetadataGate.virtualHosts = [ "comet" ];
      };
      services.nginx = {
        enable = true;
        appendHttpConfig = vhosts.httpConfig;
        inherit (vhosts) virtualHosts;
      };
      systemd.services.stub-torznab = {
        wantedBy = [ "multi-user.target" ];
        before = [ "comet.service" ];
        serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 ${torznab} ${toString bitmagnetPort}";
      };
      users.users.probe = {
        isNormalUser = true;
        uid = 1500;
      };
      environment.systemPackages = [
        pkgs.curl
        pkgs.jq
        (pkgs.python3.withPackages (_: [ ]))
      ];
    };
  testScript = ''
    import json
    som.wait_for_unit("nginx.service")
    som.wait_for_unit("stub-torznab.service")
    som.wait_for_unit("comet.service")
    som.wait_for_open_port(${toString backendPort}, timeout=300)

    with subtest("native listener: /health through the cgroup filter"):
        som.wait_until_succeeds("curl -sf -m 5 http://127.0.0.1:${toString backendPort}/health", timeout=300)
        out = som.succeed("ss -Hltnpe 'sport = :${toString backendPort}'")
        assert "127.0.0.1:${toString backendPort}" in out and "uid:1229" in out, out

    lan = "http://127.0.0.1:${toString port}"
    lh = "-H 'Host: som.lan'"
    tok = som.succeed("sed -n 's/^PUBLIC_API_TOKEN=//p' /run/test-vars/comet-addon/env").strip()
    assert len(tok) == 48, "token"

    def code(path, extra=""):
        return som.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' {extra} {lh} '{lan}{path}' || true").strip()

    with subtest("manifest under the token"):
        m: dict = json.loads(som.succeed(f"curl -sf {lh} {lan}/s/{tok}/manifest.json"))
        assert m["name"] == "Comet (bitmagnet)", m
        assert m["resources"][0]["name"] == "stream", m
        assert "tt" in m["resources"][0]["idPrefixes"], m
        cfg = som.succeed("printf %s '{\"maxResultsPerResolution\":0}' | base64 -w0").strip()
        m2: dict = json.loads(som.succeed(f"curl -sf {lh} {lan}/s/{tok}/{cfg}/manifest.json"))
        assert m2["id"] == m["id"], m2

    with subtest("stream: bitmagnet's torrents as infoHash streams"):
        som.succeed("runuser -u comet -- python3 ${seed}")
        s: dict = json.loads(som.succeed(f"curl -sf -m 120 {lh} {lan}/s/{tok}/stream/movie/tt0209144.json"))
        streams = s["streams"]
        hashes = {x.get("infoHash") for x in streams}
        assert "ea69e4ca8642766ba3bfa2b0267e2cc53777afb2" in hashes, s
        for x in streams:
            if x.get("infoHash"):
                assert "url" not in x, x
                assert f"dht:{x['infoHash']}" in x["sources"], x
        queries = som.succeed("cat /tmp/torznab.log")
        assert "imdbid=tt0209144" in queries and "t=movie" in queries, queries

    with subtest("wrong token, other routes refused"):
        assert code("/s/wrongtoken/manifest.json") == "404"
        for p in ["/", "/configure", f"/s/{tok}/configure", "/admin", "/admin/api/metrics",
                  "/docs", "/health", f"/s/{tok}/torznab/api", "/kodi/generate_setup_code",
                  f"/s/{tok}/manifest", f"/s/{tok}/streams",
                  f"/s/{tok}/x/playback/abc/0/0/n/n", "/manifest.json"]:
            c = code(p)
            assert c == "403", (p, c)
        for p in [f"/s/{tok}/stream/movie/..%2f..%2fadmin.json",
                  f"/s/{tok}/%2e%2e/configure/manifest.json"]:
            assert code(p, "--path-as-is") in ("400", "403"), p

    with subtest("add-on rate limit"):
        codes = som.succeed(
            f"for i in $(seq 1 60); do curl -s -o /dev/null -w '%{{http_code}}\\n' {lh} '{lan}/s/{tok}/manifest.json'; done"
        ).split()
        assert codes[0] == "200" and "429" in codes, codes

    with subtest("state: the existing comet.db is used in place across restarts"):
        som.succeed("systemctl stop comet.service")
        som.succeed("test -s /var/lib/comet/data/comet.db")
        assert som.succeed("stat -c %U /var/lib/comet/data/comet.db").strip() == "comet"
        som.succeed("systemctl start comet.service")
        som.wait_until_succeeds("curl -sf -m 5 http://127.0.0.1:${toString backendPort}/health", timeout=120)
        out = som.succeed("runuser -u comet -- python3 -c \"import sqlite3; print(sqlite3.connect('/var/lib/comet/data/comet.db').execute('SELECT title FROM media_metadata_cache').fetchall())\"")
        assert "Memento" in out, out
        s = json.loads(som.succeed(f"curl -sf -m 120 {lh} {lan}/s/{tok}/stream/movie/tt0209144.json"))
        assert any(x.get("infoHash") == "ea69e4ca8642766ba3bfa2b0267e2cc53777afb2" for x in s["streams"]), s

    with subtest("egress: uid comet reaches bitmagnet and its own port only"):
        som.succeed("runuser -u comet -- curl -sf -m 5 -o /dev/null 'http://127.0.0.1:${toString bitmagnetPort}/torznab/api'")
        som.fail("runuser -u comet -- curl -sS -m 5 http://127.0.0.1:${toString port}/")
        # the LAN: comet-egress resets at once (not the loopback chain:
        # a LAN address that is not this host's)
        # ConnectionRefusedError = the TCP reset; without the table the
        # unanswered ARP would end in a timeout / EHOSTUNREACH instead
        out = som.succeed(
            "runuser -u comet -- ${pkgs.python3}/bin/python3 -c "
            "'import socket\ntry:\n socket.create_connection((\"192.168.1.254\", 80), 2)\n print(\"connected\")\n"
            "except Exception as e:\n print(type(e).__name__)'"
        ).strip()
        assert out == "ConnectionRefusedError", out
        som.succeed("nft list table inet comet-egress | grep -q 'reject with tcp reset'")

    with subtest("backend port: only root, nginx and comet dial it"):
        som.fail("runuser -u probe -- curl -sS -m 5 http://127.0.0.1:${toString backendPort}/health")
        som.succeed("curl -sf -m 5 http://127.0.0.1:${toString backendPort}/health")

    with subtest("answer gate: another uid's listener on the backend port gets no handshake"):
        som.succeed("systemctl stop comet.service")
        som.succeed(
            "systemd-run --uid=probe --unit=hijack ${pkgs.python3}/bin/python3 -c "
            "'import socket,time; s=socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); "
            "s.bind((\"127.0.0.1\", ${toString backendPort})); s.listen(0); time.sleep(600)'"
        )
        som.wait_until_succeeds("ss -Hltn | grep -q '127.0.0.1:${toString backendPort} '")
        som.fail("timeout 8 ${pkgs.python3}/bin/python3 -c "
                 "'import socket; socket.create_connection((\"127.0.0.1\", ${toString backendPort}), 5)'")
        som.succeed("systemctl stop hijack.service; systemctl start comet.service")
        som.wait_until_succeeds("curl -sf -m 5 http://127.0.0.1:${toString backendPort}/health", timeout=120)
  '';
}
