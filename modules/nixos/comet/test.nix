# Comet with som's settings against a stub bitmagnet (checks.x86_64-linux.comet):
# a VM (podman), the pinned image (./image.nix, as a fixed-output tarball),
# Comet's environment from ./env.nix, the add-on token from an env file,
# behind ./front.nix in ../lan-front's vhosts. The stub answers Torznab like
# bitmagnet (by imdbid; t=movie) on 127.0.0.1:3335. The VM has no internet,
# so Memento's metadata (Cinemeta/IMDb on som, through Mullvad) is put
# into Comet's cache first. Covered: the manifest under the token (and
# with a config segment); a stream request for tt0209144 returns the
# stub's torrents as infoHash streams with DHT sources and no URL (the
# client's engine plays them); Comet asked the stub with imdbid; no
# debrid; wrong token 404; the configure page, admin dashboard, Kodi,
# Torznab, playback and docs routes are 403 at the front; traversal 400.
# The container runs as on som: rootless podman as uid comet, pasta with
# ./network.nix's options (the port forward onto the container's
# loopback), the unit's tunnelOnly cgroup address filter, the
# comet-egress table and the uid's loopback chain; /health through the
# forward is checked first. Not covered (live only): the Mullvad tunnel
# itself, real bitmagnet; checked on som (docs/nuvio-tv.md).
{ pkgs }:
let
  inherit (pkgs) lib;
  pin = import ./image.nix;
  uid = 1229;
  network = import ./network.nix { inherit bitmagnetPort; };
  imageFile = pkgs.dockerTools.pullImage {
    imageName = pin.name;
    imageDigest = pin.digest;
    finalImageName = pin.name;
    finalImageTag = "latest";
    os = "linux";
    arch = "amd64";
    inherit (pin) hash;
  };
  port = 3344;
  backendPort = 3345;
  bitmagnetPort = 3335;
  token = "0123456789abcdef0123456789abcdef0123456789abcdef";
  front = import ./front.nix { inherit lib; } {
    backend = "127.0.0.1:${toString backendPort}";
  };
  vhosts = import ../lan-front/vhosts.nix { inherit lib; } {
    name = "comet";
    inherit port;
    inherit (front) locations;
    hostNames = [
      "som.lan"
      "127.0.0.1"
    ];
  };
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
  # Memento's metadata as Comet caches it (fresh, no aliases).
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
in
pkgs.testers.runNixOSTest {
  name = "comet";
  globalTimeout = 900;
  nodes.som = {
    virtualisation.memorySize = 3072;
    virtualisation.diskSize = 4096;
    imports = [ ../../../hyperhermes/modules/exposure.nix ];
    services.hyperhermes.exposure = {
      enable = true;
      fetchMetadataGate.virtualHosts = [ "comet" ];
    };
    networking.firewall.enable = false;
    services.nginx = {
      enable = true;
      appendHttpConfig = front.appendHttpConfig + vhosts.httpConfig;
      inherit (vhosts) virtualHosts;
    };
    environment.etc."comet.env".text = ''
      PUBLIC_API_TOKEN=${token}
      ADMIN_DASHBOARD_PASSWORD=test-admin-password-not-default
    '';
    # As on som: rootless podman as uid comet, pasta with ./network.nix's
    # options, the unit's cgroup filter as mullvad-egress' tunnelOnly sets
    # it, the comet-egress table and the uid's loopback chain. The VM's
    # default route makes pasta copy its LAN address (192.168.1.x) into
    # the namespace, as som's 192.168.8.x.
    networking.defaultGateway = "192.168.1.254";
    networking.nftables.enable = true;
    networking.nftables.tables.comet-egress = {
      family = "inet";
      content = network.egressTable {
        inherit uid;
        tunnelInterface = "wg-mullvad";
      };
    };
    networking.nftables.tables.mullvad-egress-loopback = {
      family = "inet";
      content = ''
        chain output {
          type filter hook output priority filter; policy accept;
          oifname "lo" meta skuid ${toString uid} jump uid_${toString uid}
        }
        chain uid_${toString uid} {
          ct state established,related accept
          ip daddr . meta l4proto . th dport { 127.0.0.1 . tcp . ${toString bitmagnetPort}, 127.0.0.1 . tcp . ${toString backendPort}, 127.0.0.153 . tcp . 53, 127.0.0.153 . udp . 53 } accept
          counter drop
        }
      '';
    };
    users.users.comet = {
      inherit uid;
      isSystemUser = true;
      group = "comet";
      home = "/var/lib/comet";
      createHome = true;
      linger = true;
      subUidRanges = [ { startUid = 1879113728; count = 65536; } ];
      subGidRanges = [ { startGid = 1879113728; count = 65536; } ];
    };
    users.groups.comet.gid = uid;
    virtualisation.podman.enable = true;
    virtualisation.oci-containers.backend = "podman";
    virtualisation.oci-containers.containers.comet = {
      image = "${pin.name}:latest";
      inherit imageFile;
      podman.user = "comet";
      ports = [ "127.0.0.1:${toString backendPort}:8000" ];
      volumes = [ "/var/lib/comet/data:/app/data" ];
      environmentFiles = [ "/etc/comet.env" ];
      environment = import ./env.nix {
        bitmagnetUrl = "http://127.0.0.1:${toString bitmagnetPort}";
      };
      inherit (network) extraOptions;
    };
    systemd.services.podman-comet.serviceConfig = {
      # mullvad-egress' tunnelOnly on som (../mullvad-egress/egress.nix)
      IPAddressDeny = [
        "10.0.0.0/8"
        "100.64.0.0/10"
        "127.0.0.0/8"
        "169.254.0.0/16"
        "172.16.0.0/12"
        "192.168.0.0/16"
        "::1/128"
        "fc00::/7"
        "fe80::/10"
      ];
      IPAddressAllow = network.ipAddressAllow ++ [
        "127.0.0.1"
        "127.0.0.153"
      ];
    };
    systemd.tmpfiles.rules = [ "d /var/lib/comet/data 0700 comet comet -" ];
    systemd.services.stub-torznab = {
      wantedBy = [ "multi-user.target" ];
      serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 ${torznab} ${toString bitmagnetPort}";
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
    som.wait_for_unit("podman-comet.service")
    som.wait_for_open_port(${toString backendPort}, timeout=300)

    with subtest("pasta's forward reaches Comet through the cgroup filter"):
        som.wait_until_succeeds("curl -sf -m 5 http://127.0.0.1:${toString backendPort}/health", timeout=300)

    lan = "http://127.0.0.1:${toString port}"
    lh = "-H 'Host: som.lan'"
    tok = "${token}"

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
        # schema exists after the first request; seed Memento's metadata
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
  '';
}
