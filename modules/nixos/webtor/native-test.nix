# The native Webtor (./native.nix, `hyper.webtor.native`) in a VM
# (checks.x86_64-linux.webtor-native): ./default.nix with som's shape
# (public name, Torznab indexer, an agent), the real services built from
# source on the VM's postgres, the clan vars made by their generator
# scripts; mullvad-egress, lan-front's oauth2-proxy and ZFS are stubbed (a
# directory per dataset, the gate a stub on its socket, the tunnel an
# interface that exists). No internet: no torrent is fetched.
# Covered: every service unit comes up (web-ui migrates its schema, vault
# its own, NATS has the stream and its four consumers); webtor-provision
# writes the agents' key, the add-on token and the Torznab rows (bitmagnet;
# jackett with its key file and caps snapshot; TORZNAB_TIMEOUT, _WAIT); the API
# answers the agents' key through the LAN port and refuses a wrong one;
# the add-on manifest answers through the public vhost without a login
# with the catalogs named; the app is behind the gate (307), the
# account routes are 403 (with language/token prefixes, case and slash
# tricks), the LAN port serves no UI (403), encoded traversal never reaches
# the app, the add-on rate limit answers 429 (./test.nix's front checks,
# here against the real app); / lands on Discover (302 before the gate,
# the login's way back is /discover, signed in it ends on the real Discover
# page with ./web-ui-landing.patch's link to /?home, /de/ on /de/discover);
# the old front page at /?home has the magnet field, the .torrent upload
# and no open-instance banner (WEBTOR_EXTERNAL_AUTH), a magnet POSTed to /
# reaches the app, Discover's nav has the magnet/upload forms; an episode request through
# the add-on, against a Torznab stub answering with neighbour episodes, a
# season pack and another season, lists only that episode and the pack
# (links carrying s/e for the file pick), the query sending season+ep; a
# torrent bitmagnet never matched, which only its text search answers, is
# listed by its mangled name and its files (./web-ui-unmatched.patch), not
# another show's, another episode's or a sound-only one beside it;
# /resolve accepts links signed with the
# webtor-session clan var's SESSION_SECRET and refuses others (401), and
# a held link still verifies after a web-ui restart (the podman image's
# generated secret broke them on every recreate); the unit runs
# pkgs/webtor's web-ui, which wraps exactly ./web-ui.nix (eval asserts:
# ./web-ui-resolve.patch applied, its regression tests run in checkPhase:
# detached store, warm-up, UHD caps), with the patched paths in the
# binary; the S3 store keeps an object
# as a file under stateDir/storage;
# another uid cannot dial the internal ports (redis, NATS, S3, rest-api,
# torrent-http-proxy, web-ui) nor the backend port; the egress table lets
# uid webtor reach its own services and nothing else on loopback.
# The add-on's vault catalogs ("Vault") (./web-ui-vault-catalog.patch),
# against bitmagnet/Cinemeta stubs: empty vault = empty lists; pledged
# torrents become IMDb-id items with Cinemeta's name and poster (by
# bitmagnet's match, else the name), two torrents of a film and a pack plus
# an episode of a series one item each, an unknown one a wtv: item with its
# own meta; the vault torrents lead the stream lists (⭐).
# Discover in headless Chromium (./discover-browser-test.py,
# ./web-ui-discover.patch): a 9-title watchlist without metadata rows is
# listed in full (named from a Cinemeta stub), per-type counts, the
# IMDb-rating sort on watchlist/catalog/search kept in the URL and across a
# reload, and Back from Discover entered via the logo -> Series -> a series
# -> an episode -> a stream -> the torrent page -> Save to Vault: "Back to
# Discover" lands on the episode, Back on the series, Back on the Series
# grid with the Series tab selected.
# The vault's cleaner (./vault-gc.nix) with the real vault service: three
# films stored from a web seed; one is played through the public vhost (one
# fast fetch of a small file: its share of the file counts), one
# not for 31 days, one for 29: only the second loses its pledge (points
# back), the reaper and the vault service then delete its rows and its
# object, the others stay byte for byte, and so do files beside the bucket;
# a journal that lost lines, a blind record, a broken state file and a
# stopped Webtor remove nothing; the units see no /vault.
# content-transcoder gets MAX_TRANSCODE_HEIGHT (./transcode-env.nix).
# A pack whose first file has pieces nobody offers (pkgs/webtor/
# vault-partial.patch): the other files are stored and served without the
# seed, the reaper's transfer timeout spares it, and it completes once the
# pieces are there.
# Not covered (live only): the Mullvad tunnel, real torrents, playback,
# the VAAPI encode (no GPU in a VM; pkgs/webtor's tests skip it too).
{ pkgs }:
let
  inherit (pkgs) lib;
  publicPort = 8443;
  host = "webtor.example";
  stubs = import ../lan-front/test-stubs.nix { inherit pkgs; };
  webtor = pkgs.callPackage ../../../pkgs/webtor { };
  # the podman path's web-ui (./web-ui.nix: ./web-ui-resolve.patch, its
  # regression tests in checkPhase); the native app must wrap exactly it
  webUiBin = pkgs.callPackage ./web-ui.nix { };
  # Torznab stub on bitmagnet's port: logs each query's parameters to
  # /tmp/torznab-queries, answers with E01, E02, E05, the season pack and
  # S02E02 (single-episode torrents of one season, as Jackett's sites
  # return them for an episode request); an id query with ep= gets no
  # season pack, as bitmagnet answers it: the pack comes only from the
  # season-only twin, for the provisioned row with its caps NULL like som's
  torznabStub = pkgs.writeText "torznab-stub.py" ''
    import http.server, urllib.parse
    ITEMS = [("S01E01", "1"), ("S01E05", "5"), ("S01E02", "2"), ("Season 1", "f"), ("S02E02", "c")]
    # infohash -> (name, files): a mangled name (archive.org's), another show,
    # another episode, sound only
    UNMATCHED = {
        "7" * 40: ("nathan.for.-you.-s-01-e-02.1080p.-web-dl", ["Nathan.for.You.S01E02.1080p.WEB-DL.mp4", "Nathan.for.You.S01E02.1080p.WEB-DL.mkv"]),
        "8" * 40: ("Nathan for You Confidential S01E02 1080p", ["Nathan.for.You.Confidential.S01E02.1080p.mkv"]),
        "9" * 40: ("nathan.for.-you.-s-01-e-03.1080p.-web-dl", ["Nathan.for.You.S01E03.1080p.WEB-DL.mkv"]),
        "6" * 40: ("Nathan for You S01E02 FLAC", ["Nathan for You S01E02.flac"]),
    }
    def feed(q):
        p = urllib.parse.parse_qs(q)
        strict = "imdbid" in p and "ep" in p
        out = ['<?xml version="1.0" encoding="UTF-8"?><rss version="2.0" xmlns:torznab="http://torznab.com/schemas/2015/feed"><channel>']
        if p.get("t") == ["search"]:
            # bitmagnet's text search: also what it never matched to a work,
            # which no id query above answers
            items = [(t, h) for h, (t, _) in UNMATCHED.items()]
            out += [f'<item><title>{t}</title><size>1500000000</size><torznab:attr name="infohash" value="{h}"/></item>' for t, h in items]
            return "".join(out + ["</channel></rss>"]).encode()
        for n, (tag, h) in enumerate(ITEMS):
            if strict and tag.startswith("Season"):
                continue
            out.append(f'<item><title>Nathan for You {tag} 1080p WEB-DL</title><size>1500000000</size>'
                       f'<torznab:attr name="seeders" value="{200 - n}"/>'
                       f'<torznab:attr name="infohash" value="{h * 40}"/></item>')
        out.append("</channel></rss>")
        return "".join(out).encode()
    import json
    # bitmagnet's GraphQL (POST /graphql) and Cinemeta (/cinemeta/...) for
    # the vault catalogs: bitmagnet knows the first Matrix torrent,
    # Cinemeta The Matrix and Nathan for You
    MATRIX = {"id": "tt0133093", "imdb_id": "tt0133093", "type": "movie", "name": "The Matrix",
              "poster": "http://img.example/matrix.jpg", "releaseInfo": "1999"}
    NATHAN = {"id": "tt2297757", "imdb_id": "tt2297757", "type": "series", "name": "Nathan for You",
              "poster": "http://img.example/nathan.jpg", "releaseInfo": "2013-2017",
              "videos": [{"id": "tt2297757:1:2", "season": 1, "episode": 2}]}
    def cinemeta(path):
        if path == "/cinemeta/meta/movie/tt0133093.json":
            return {"meta": MATRIX}
        if path == "/cinemeta/meta/series/tt2297757.json":
            return {"meta": NATHAN}
        if path.startswith("/cinemeta/catalog/movie/top/search=The%20Matrix"):
            return {"metas": [MATRIX]}
        if path.startswith("/cinemeta/catalog/series/top/search=Nathan%20for%20You"):
            return {"metas": [NATHAN]}
        if path.startswith("/cinemeta/catalog/"):
            return {"metas": []}
        return None
    class H(http.server.BaseHTTPRequestHandler):
        def reply(self, obj, code=200):
            b = json.dumps(obj).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(b)))
            self.end_headers()
            self.wfile.write(b)
        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            with open("/tmp/bitmagnet-queries", "a") as f:
                f.write(json.dumps(body["variables"]) + "\n")
            items = []
            if body["variables"]["h"] == ["a" * 40]:
                items = [{"contentType": "movie", "content": {"attributes": [{"source": "imdb", "key": "id", "value": "tt0133093"}]}}]
            files = []
            for h in body["variables"]["h"]:
                if h in UNMATCHED and "f" in body["variables"]:
                    items.append({"infoHash": h, "contentType": None, "contentId": None, "content": None, "torrent": {"filesStatus": "multi"}})
                    files += [{"infoHash": h, "path": f, "size": 600000000 + n, "fileType": None if f.endswith("flac") else "video"}
                              for n, f in enumerate(UNMATCHED[h][1])]
            self.reply({"data": {"torrentContent": {"search": {"items": items}}, "torrent": {"files": {"items": files}}}})
        def do_GET(self):
            if self.path.startswith("/cinemeta/"):
                r = cinemeta(self.path)
                return self.reply(r) if r is not None else self.reply({"err": "not found"}, 404)
            q = urllib.parse.urlparse(self.path).query
            with open("/tmp/torznab-queries", "a") as f:
                f.write(q + "\n")
            b = feed(q)
            self.send_response(200)
            self.send_header("Content-Type", "application/rss+xml")
            self.send_header("Content-Length", str(len(b)))
            self.end_headers()
            self.wfile.write(b)
    http.server.ThreadingHTTPServer(("127.0.0.1", 3333), H).serve_forever()
  '';
  stubOptions = import ./test-stub-options.nix { inherit pkgs; };
  # Discover in headless Chromium (./discover-browser-test.py)
  browserPython = pkgs.python3.withPackages (ps: [ ps.playwright ]);
  browsers = pkgs.playwright-driver.browsers.override {
    withFirefox = false;
    withWebkit = false;
    withFfmpeg = false;
  };
  # a tiny single-file torrent (bencoded by hand), stored through the API
  # for the stream the browser picks
  mkTorrent = pkgs.writeText "mk-torrent.py" ''
    import hashlib, sys
    data = b"x" * 16384
    def b(v):
        if isinstance(v, int): return b"i%de" % v
        if isinstance(v, bytes): return b"%d:%s" % (len(v), v)
        if isinstance(v, str): return b(v.encode())
        if isinstance(v, dict): return b"d" + b"".join(b(k) + b(v[k]) for k in sorted(v)) + b"e"
    info = {"length": len(data), "name": "Nathan.for.You.S01E02.1080p.WEB-DL.mkv",
            "piece length": 16384, "pieces": hashlib.sha1(data).digest()}
    open(sys.argv[1], "wb").write(b({"announce": "udp://127.0.0.1:1/announce", "info": info}))
    print(hashlib.sha1(b(info)).hexdigest())
  '';
  # films for the vault: random bytes and a torrent with a web seed each
  mkFilms = pkgs.writeText "mk-films.py" ''
    import hashlib, os
    def b(v):
        if isinstance(v, int): return b"i%de" % v
        if isinstance(v, bytes): return b"%d:%s" % (len(v), v)
        if isinstance(v, str): return b(v.encode())
        if isinstance(v, list): return b"l" + b"".join(b(x) for x in v) + b"e"
        if isinstance(v, dict): return b"d" + b"".join(b(k) + b(v[k]) for k in sorted(v)) + b"e"
    os.makedirs("/srv/seed", exist_ok=True)
    P = 2 ** 20
    for name in ("played", "old", "young"):
        data = os.urandom(40 * P)
        open(f"/srv/seed/{name}.mkv", "wb").write(data)
        info = {"length": len(data), "name": f"{name}.mkv", "piece length": P,
                "pieces": b"".join(hashlib.sha1(data[i:i + P]).digest() for i in range(0, len(data), P))}
        open(f"/srv/{name}.torrent", "wb").write(b({"info": info, "url-list": ["http://127.0.0.1:3334/"]}))
        print(name, hashlib.sha1(b(info)).hexdigest(), hashlib.sha256(data).hexdigest())
  '';
  # a pack of three files that share pieces, without a web seed
  mkPack = pkgs.writeText "mk-pack.py" ''
    import hashlib, os, sys
    exec(open(sys.argv[1]).read().split("os.makedirs")[0])
    ROOT = sys.argv[2] if len(sys.argv) > 2 else "/srv"
    P = 2 ** 20
    datas = [os.urandom(9 * P + 77), os.urandom(7 * P + 5), os.urandom(6 * P + 123)]
    data = b"".join(datas)
    open(f"{ROOT}/pack.data", "wb").write(data)
    info = {"files": [{"length": len(d), "path": [f"e{n}.mkv"]} for n, d in enumerate(datas, 1)],
            "name": "pack", "piece length": P,
            "pieces": b"".join(hashlib.sha1(data[i:i + P]).digest() for i in range(0, len(data), P))}
    open(f"{ROOT}/pack.torrent", "wb").write(b({"announce": "http://127.0.0.1:3335/announce", "info": info}))
    print(hashlib.sha1(b(info)).hexdigest(), *(hashlib.sha256(d).hexdigest() for d in datas))
  '';
  # its tracker and only peer: lacks a piece in the middle of the first file
  packPeer = pkgs.writeText "pack-peer.py" ''
    import hashlib, os, socket, struct, sys, threading, time
    from http.server import BaseHTTPRequestHandler, HTTPServer
    # A tracker (3335) and the one peer it names (3336): offers /srv/pack.data but
    # for piece 3, until /srv/pack.whole exists.
    P = 2 ** 20
    IH = bytes.fromhex(sys.argv[1])
    ROOT = sys.argv[2] if len(sys.argv) > 2 else "/srv"
    DATA = open(f"{ROOT}/pack.data", "rb").read()
    N = (len(DATA) + P - 1) // P
    HOLE = 3

    def whole():
        return os.path.exists(f"{ROOT}/pack.whole")

    class Tracker(BaseHTTPRequestHandler):
        def do_GET(self):
            peers = socket.inet_aton("127.0.0.1") + struct.pack(">H", 3336)
            body = b"d8:completei0e10:incompletei1e8:intervali60e12:min intervali10e5:peers6:" + peers + b"e"
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    def exact(c, n):
        b = b""
        while len(b) < n:
            x = c.recv(n - len(b))
            if not x:
                raise EOFError
            b += x
        return b

    def serve(c):
        try:
            h = exact(c, 68)
            if h[:20] != b"\x13BitTorrent protocol" or h[28:48] != IH:
                return  # an encrypted handshake: the client comes again in plain
            lock = threading.Lock()
            def send(i, p=b""):
                with lock:
                    c.sendall(struct.pack(">IB", 1 + len(p), i) + p)
            had = whole()
            bits = bytearray((N + 7) // 8)
            for i in range(N):
                if had or i != HOLE:
                    bits[i // 8] |= 128 >> i % 8
            c.sendall(h[:20] + bytes(8) + IH + b"-XX0001-" + os.urandom(12))
            send(5, bytes(bits))
            send(1)
            def tend():
                n = 0
                try:
                    while True:
                        time.sleep(1)
                        n += 1
                        if not had and whole():
                            send(4, struct.pack(">I", HOLE))
                            return
                        if n % 50 == 0:
                            with lock:
                                c.sendall(bytes(4))
                except OSError:
                    pass
            threading.Thread(target=tend, daemon=True).start()
            while True:
                n = struct.unpack(">I", exact(c, 4))[0]
                m = exact(c, n)
                if n and m[0] == 6:
                    i, off, size = struct.unpack(">III", m[1:13])
                    if i != HOLE or whole():
                        send(7, m[1:9] + DATA[i * P + off:i * P + off + size])
        except (EOFError, OSError):
            pass
        finally:
            c.close()

    threading.Thread(target=HTTPServer(("127.0.0.1", 3335), Tracker).serve_forever, daemon=True).start()
    s = socket.socket()
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("127.0.0.1", 3336))
    s.listen(50)
    while True:
        threading.Thread(target=serve, args=(s.accept()[0],), daemon=True).start()
  '';
in
assert webtor.web-ui.unwrapped.drvPath == webUiBin.drvPath;
assert lib.elem ./web-ui-resolve.patch webUiBin.patches;
assert webUiBin.doCheck && lib.hasInfix "services/link_resolver" webUiBin.checkPhase;
pkgs.testers.runNixOSTest {
  name = "webtor-native";
  globalTimeout = 2700;
  node.specialArgs.inputs.hyperhermes.lib.mkAgentSkill = import ../../../hyperhermes/lib/agent-skill.nix;
  nodes.som =
    { config, ... }:
    let
      cfg = config.hyper.webtor;
      front = import ./front.nix { inherit lib; } {
        backend = "127.0.0.1:${toString cfg.backendPort}";
      };
      vhosts = import ../lan-front/vhosts.nix { inherit lib; } {
        name = "webtor";
        inherit (cfg) port;
        inherit (front) locations lanLocations publicLocations;
        passCookies = [ "session" ];
        hostNames = [
          "som.lan"
          "127.0.0.1"
        ];
        public = stubs.public {
          inherit host;
          port = publicPort;
        };
      };
      gens = config.clan.core.vars.generators;
      makeVars = lib.concatStrings (
        lib.mapAttrsToList (n: g: ''
          if [ ! -d /run/test-vars/${n} ]; then
            out=$(mktemp -d)
            (export out; PATH=${lib.makeBinPath (g.runtimeInputs or [ ])}:${pkgs.coreutils}/bin:${pkgs.bash}/bin; ${pkgs.writeShellScript "gen-${n}" g.script})
            chmod 0755 "$out"
            ${lib.concatStrings (
              lib.mapAttrsToList (
                f: fc:
                lib.optionalString (fc.owner or null != null) ''chown ${fc.owner} "$out"/${f}''
                + "\n"
              ) g.files
            )}
            mv "$out" /run/test-vars/${n}
          fi
        '') gens
      );
    in
    {
      imports = [
        stubOptions
        # ../nuvio-addon's line for the vault's cleaner, from a stand-in
        { options.hyper.nuvioAddon.enable = lib.mkOption { default = true; }; }
        ./default.nix
        ../../../hyperhermes/modules/exposure.nix
      ];
      disabledModules = [ ../lan-front ];
      virtualisation = {
        memorySize = 4096;
        diskSize = 4096;
        cores = 4;
      };
      hyper.webtor = {
        enable = true;
        native = true;
        publicHost = host;
        dataDataset = "test/webtor-data";
        stateDataset = "test/webtor";
        torznab = {
          indexers.bitmagnet = "http://127.0.0.1:3333/torznab/api";
          # som's Jackett row: a key from a file, a caps snapshot
          indexers.jackett = {
            url = "http://127.0.0.1:9117/api/v2.0/indexers/all/results/torznab/api";
            apiKeyFile = "/run/test-vars/jackett-api/key";
            caps = {
              movieParams = [ "q" ];
              categories = [ 2000 ];
            };
          };
          timeout = "8s";
          wait = "3s";
          loopbackPorts = [
            3333
            3334 # the films' web seed
            3335 # the pack's tracker and peer
            3336
          ];
        };
        vaultGc.front = "http://127.0.0.1:${toString publicPort}";
        # the stubs above (no internet in the VM)
        vaultCatalog = {
          bitmagnetUrl = "http://127.0.0.1:3333/graphql";
          cinemetaUrl = "http://127.0.0.1:3333/cinemeta";
        };
      };
      # ZFS stand-in: the storage units only check the mountpoint
      systemd.services.webtor-storage-data = lib.mkForce {
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = "install -d -o webtor -g webtor -m 0700 /var/lib/webtor/data";
      };
      systemd.services.webtor-storage-state = lib.mkForce {
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          install -d -o webtor -g webtor -m 0700 /var/lib/webtor/state
          install -d -o webtor -g webtor -m 0700 /var/lib/webtor/state/storage /var/lib/webtor/state/dump
        '';
      };
      # the crawler tunnel's interface, so the egress table loads
      systemd.network.enable = true;
      networking.useNetworkd = true;
      systemd.network.netdevs."10-wg-mv-crawler".netdevConfig = {
        Name = "wg-mv-crawler";
        Kind = "dummy";
      };
      networking.nftables.enable = true;
      networking.firewall.enable = false;
      systemd.services.test-vars = {
        wantedBy = [ "multi-user.target" ];
        before = [
          "webtor.target"
          "webtor-db.service"
        ];
        requiredBy = [
          "webtor-db.service"
          "webtor-provision.service"
        ];
        path = [ pkgs.coreutils ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          set -eu
          install -d -m 0755 /run/test-vars
          ${makeVars}
          install -d -m 0755 /run/test-vars/jackett-api
          printf 0123456789abcdef0123456789abcdef > /run/test-vars/jackett-api/key
        '';
      };
      services.hyperhermes.exposure = {
        enable = true;
        fetchMetadataGate.virtualHosts = [
          "webtor"
          "webtor-public"
        ];
      };
      services.nginx = {
        enable = true;
        appendHttpConfig = vhosts.httpConfig;
        # the browser (./discover-browser-test.py) reaches the public vhost
        # as http://localhost:8443: a plain-HTTP origin a browser still
        # treats as secure (web-ui's session cookie is Secure, DOMAIN https)
        virtualHosts = lib.recursiveUpdate vhosts.virtualHosts {
          webtor-public.serverAliases = [ "localhost" ];
        };
      };
      systemd.services.stub-oauth2 = (stubs.services { backendPort = 1; }).stub-oauth2;
      # bitmagnet's Torznab row: a stub answering every search with the
      # shape a title search of Jackett's aggregate feed returns for one
      # episode (neighbour episodes, the season pack, another season)
      systemd.services.stub-torznab = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 ${torznabStub}";
      };
      systemd.services.webtor-torrent-web-seeder.environment.ALLOW_LOCAL_NETWORKS = "true";
      systemd.services.nuvio-addon = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          Type = "oneshot";
          User = "nuvio-addon";
        };
        script = "echo \"<7>$(cat /run/opened || echo recording)\"";
      };
      # the cleaner runs when the test says so
      systemd.timers.webtor-vault-gc.enable = false;
      systemd.timers.webtor-vault-gc-track.enable = false;
      services.journald.settings.Journal.RateLimitBurst = 0;
      users.users.probe = {
        isNormalUser = true;
        uid = 1500;
      };
      # above 999 as in service: journald gives it its own files
      users.users.nuvio-addon = {
        isNormalUser = true;
        uid = 1234;
      };
      environment.systemPackages = [
        browserPython
        pkgs.curl
        pkgs.jq
        pkgs.natscli
        pkgs.awscli2
        pkgs.binutils
        config.services.postgresql.finalPackage
      ];
    };

  testScript = ''
    import json, base64
    ${builtins.readFile ../../../hyperhermes/lib/vm-test/units_up.py}
    som.wait_for_unit("test-vars.service")
    som.wait_for_unit("nginx.service")
    units = ["webtor-redis", "webtor-nats", "webtor-s3", "webtor-db", "webtor-torrent-store",
             "webtor-magnet2torrent", "webtor-torrent-web-seeder", "webtor-torrent-web-seeder-cleaner",
             "webtor-torrent-http-proxy", "webtor-content-transcoder", "webtor-content-prober",
             "webtor-torrent-archiver", "webtor-srt2vtt", "webtor-external-proxy", "webtor-rest-api",
             "webtor-vault", "webtor-web-ui", "webtor-nginx"]
    with units_up(som, *units):
        for u in units:
            som.wait_for_unit(f"{u}.service", timeout=600)
        som.wait_for_open_port(3350, timeout=300)
        som.wait_for_open_port(3341)
        som.wait_for_unit("webtor-provision.service", timeout=900)

    lan = "http://127.0.0.1:3340"
    lh = "-H 'Host: som.lan'"
    pub = "http://127.0.0.1:${toString publicPort}"
    ph = "-H 'Host: ${host}'"
    ok = "-H 'Cookie: _stub_session=ok'"
    def code(args):
        return som.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' {args} || true").strip()
    key = som.succeed("cat /run/test-vars/webtor-api/key").strip()
    tok = som.succeed("cat /run/test-vars/webtor-stremio/token").strip()

    def env(u):
        pid = som.succeed(f"systemctl show -p MainPID --value {u}.service").strip()
        return som.succeed(f"tr '\\0' '\\n' < /proc/{pid}/environ")

    with subtest("swarm: seeder limits and the tracker list reach the services"):
        e = env("webtor-torrent-web-seeder")
        for kv in ["MAX_READAHEAD=1GB", "MAX_UNVERIFIED_BYTES=512MB", "VAULT_YIELD_READAHEAD=16MB", "ESTABLISHED_CONNS_PER_TORRENT=200", "DIAL_RATE_LIMIT=60"]:
            assert kv in e.splitlines(), kv
        for u in ["webtor-torrent-store", "webtor-magnet2torrent"]:
            assert "udp://tracker.bittor.pw:1337/announce" in env(u), u
        # 4K: a video over 1080p is encoded down instead of refused
        # (./transcode-env.nix); no vaapiDevice here: no GPU env
        e = env("webtor-content-transcoder").splitlines()
        assert "MAX_TRANSCODE_HEIGHT=1080" in e and not any(l.startswith("VAAPI_DEVICE=") for l in e), e

    with subtest("S3 store: no O_TMPFILE (./s3-env.nix: slow on ZFS)"):
        assert "VGW_DISABLE_OTMP=true" in env("webtor-s3").splitlines()

    with subtest("NATS: stream common and the four consumers"):
        out = som.succeed("nats -s nats://127.0.0.1:3368 consumer ls common -n")
        for c in ["web-ui-resource-vaulted", "web-ui-resource-banned", "web-ui-user-updated", "vault-resource-banned"]:
            assert c in out, out

    with subtest("provision: tokens and Torznab rows in the app's database"):
        q = "SELECT name, scope FROM access_token ORDER BY name"
        out = som.succeed(f"echo \"{q}\" | runuser -u webtor -- psql -h /run/postgresql -d webtor -tA")
        assert "hermes-agents|{api:read,api:write}" in out and "stremio|{stremio:read}" in out, out
        out = som.succeed("echo 'SELECT name, url, enabled FROM torznab_indexer' | runuser -u webtor -- psql -h /run/postgresql -d webtor -tA")
        rows = sorted(out.strip().splitlines())
        assert rows == ["bitmagnet|http://127.0.0.1:3333/torznab/api|t",
                        "jackett|http://127.0.0.1:9117/api/v2.0/indexers/all/results/torznab/api|t"], rows
        q = "SELECT name, coalesce(api_key, '-'), coalesce(caps->>'movieParams', '-') FROM torznab_indexer ORDER BY name"
        out = som.succeed(f"echo \"{q}\" | runuser -u webtor -- psql -h /run/postgresql -d webtor -tA")
        assert out.split() == ["bitmagnet|-|-", 'jackett|0123456789abcdef0123456789abcdef|["q"]'], out
        e = som.succeed("tr '\\0' '\\n' < /proc/$(systemctl show -p MainPID --value webtor-web-ui.service)/environ")
        assert "TORZNAB_TIMEOUT=8s" in e.splitlines(), "TORZNAB_TIMEOUT"
        assert "TORZNAB_WAIT=3s" in e.splitlines(), "TORZNAB_WAIT"
        out = som.succeed("echo 'SELECT count(*) FROM gopg_migrations' | runuser -u webtor -- psql -h /run/postgresql -d webtor_vault -tA")
        assert int(out.strip()) > 0, out

    with subtest("API: the agents' key through the LAN port"):
        out = som.succeed(f"curl -sf {lh} -H 'Authorization: Bearer {key}' {lan}/api/v1/profile")
        assert json.loads(out), out
        assert code(f"{lh} -H 'Authorization: Bearer 00000000-0000-4000-8000-000000000000' {lan}/api/v1/profile") in ("401", "403"), "bad key accepted"

    with subtest("add-on manifest: ungated on both vhosts, catalogs named"):
        for base, hh in [(pub, ph), (lan, lh)]:
            m = json.loads(som.succeed(f"curl -sf {hh} '{base}/token/{tok}/stremio/manifest.json'"))
            assert [(c["type"], c["id"], c.get("name")) for c in m["catalogs"]] == [
                ("movie", "webtor-vault", "Vault"), ("series", "webtor-vault", "Vault"),
                ("movie", "Webtor.io", "Webtor"), ("series", "Webtor.io", "Webtor")], m

    def catalog(ct):
        return json.loads(som.succeed(f"curl -sf -m 60 {ph} '{pub}/token/{tok}/stremio/catalog/{ct}/webtor-vault.json'"))

    with subtest("vault catalogs: an empty vault is an empty list"):
        e = som.succeed("tr '\\0' '\\n' < /proc/$(systemctl show -p MainPID --value webtor-web-ui.service)/environ")
        assert "STREMIO_VAULT_BITMAGNET_URL=http://127.0.0.1:3333/graphql" in e.splitlines(), "bitmagnet url"
        for ct in ["movie", "series"]:
            assert catalog(ct) == {"metas": []}, ct

    with subtest("vault catalogs: vault items with IMDb ids and posters, series grouped"):
        # five pledges of the one account: two torrents of one film (one
        # known to bitmagnet, one by name in Cinemeta), a season pack and a
        # single episode of one series, a torrent nothing identifies
        # (hash, torrent name, age in minutes: "a" is the newest)
        pledges = [("a" * 40, "The.Matrix.1999.2160p.UHD.BluRay.x265", 1),
                   ("b" * 40, "The Matrix (1999) 1080p BluRay", 2),
                   ("c" * 40, "Nathan.for.You.Season.1.1080p.WEB-DL", 3),
                   ("d" * 40, "Nathan for You S01E05 720p", 4),
                   ("e" * 40, "Qwzx Home Video 2003", 5)]
        usertab = chr(34) + "user" + chr(34)
        sql = "".join(
            f"INSERT INTO vault.resource (resource_id, required_vp, name) VALUES ('{h}', 1, '{n}'); "
            f"INSERT INTO vault.pledge (resource_id, user_id, amount, created_at) "
            f"SELECT '{h}', user_id, 1, now() - interval '{age} minutes' FROM {usertab} WHERE email = 'admin'; "
            for h, n, age in pledges)
        b = base64.b64encode(sql.encode()).decode()
        som.succeed(f"echo {b} | base64 -d | runuser -u webtor -- psql -h /run/postgresql -d webtor -v ON_ERROR_STOP=1 -q")
        movies = catalog("movie")["metas"]
        assert [(m["id"], m["type"], m["name"], m["poster"], m.get("releaseInfo")) for m in movies] == [
            ("tt0133093", "movie", "The Matrix", "http://img.example/matrix.jpg", "1999"),
            ("wtv:" + "e" * 40, "movie", "Qwzx Home Video", "", "2003")], movies
        series = catalog("series")["metas"]
        assert [(m["id"], m["name"], m["poster"]) for m in series] == [
            ("tt2297757", "Nathan for You", "http://img.example/nathan.jpg")], series
        assert '"h": ["' + "a" * 40 + '"]' in som.succeed("cat /tmp/bitmagnet-queries")
        # later pages of the one-page catalog are empty
        out = json.loads(som.succeed(f"curl -sf {ph} '{pub}/token/{tok}/stremio/catalog/movie/webtor-vault/skip=100.json'"))
        assert out == {"metas": []}, out

    with subtest("vault: metas (Cinemeta's for vault titles, own for wtv: ids)"):
        # needs: vault catalogs: vault items
        m = json.loads(som.succeed(f"curl -sf {ph} '{pub}/token/{tok}/stremio/meta/series/tt2297757.json'"))["meta"]
        assert m["name"] == "Nathan for You" and m["videos"][0]["id"] == "tt2297757:1:2", m
        m = json.loads(som.succeed(f"curl -sf {ph} '{pub}/token/{tok}/stremio/meta/movie/wtv:{'e' * 40}.json'"))["meta"]
        assert m["id"] == "wtv:" + "e" * 40 and m["name"] == "Qwzx Home Video", m

    with subtest("vault: its torrents lead the film's and the episode's stream lists"):
        # needs: vault catalogs: vault items
        def hashes(ct, cid):
            st = json.loads(som.succeed(f"curl -sf -m 60 {ph} '{pub}/token/{tok}/stremio/stream/{ct}/{cid}.json'"))["streams"]
            return [s.get("infoHash") or s["url"] for s in st], st
        hs, st = hashes("movie", "tt0133093")
        assert hs[:2] == ["a" * 40, "b" * 40], st
        assert all(s["name"].startswith("⭐") and "\nVault" in s["name"] for s in st[:2]), st
        hs, st = hashes("series", "tt2297757:1:5")
        assert hs[:2] == ["c" * 40, "d" * 40], st
        hs, st = hashes("series", "tt2297757:1:2")
        assert hs[0] == "c" * 40 and "d" * 40 not in hs, st
        # the vault empty again for the subtests below (the Torznab stub's
        # hashes overlap these)
        som.succeed("echo 'DELETE FROM vault.pledge; DELETE FROM vault.resource' | runuser -u webtor -- psql -h /run/postgresql -d webtor -v ON_ERROR_STOP=1 -q")
        for ct in ["movie", "series"]:
            assert catalog(ct) == {"metas": []}, ct

    with subtest("front: app gated, account routes refused, no UI on the LAN port"):
        out = som.succeed(f"curl -s -o /dev/null -w '%{{http_code}} %{{redirect_url}}' {ph} '{pub}/discover'")
        assert out.startswith("307 https://${host}/oauth2/start"), out
        assert code(f"{ph} {ok} '{pub}/discover'") == "200"
        assert code(f"-X POST {ph} {ok} '{pub}/profile/password'") == "403"
        assert code(f"{ph} {ok} '{pub}/profile/export'") == "403"
        assert code(f"{lh} {lan}/") == "403"
        assert code(f"{lh} {lan}/de/") == "403"

    with subtest("landing: / is Discover, signed in or after the login"):
        # not signed in: / -> /discover -> the login, back to /discover
        out = som.succeed(f"curl -s -o /dev/null -w '%{{http_code}} %{{redirect_url}}' {ph} '{pub}/'")
        assert out == "302 http://127.0.0.1:${toString publicPort}/discover", out
        out = som.succeed(f"curl -s -o /dev/null -w '%{{http_code}} %{{redirect_url}}' {ph} '{pub}/discover'")
        assert out == "307 https://${host}/oauth2/start?rd=https://${host}/discover", out
        # signed in: following the redirect ends on the real Discover page
        out = som.succeed(f"curl -sfL -w '\\n%{{url_effective}}' {ph} {ok} '{pub}/'")
        body, url = out.rsplit("\n", 1)
        assert url == f"{pub}/discover", url
        assert "<title>Discover | Webtor.io</title>" in body and 'id="discover-mount"' in body, body[:300]
        # ./web-ui-landing.patch: the old front page, linked from Discover
        assert 'id="hyper-old-front" href="/?home"' in body, "no link to the old front page"
        out = som.succeed(f"curl -sfL -w '\\n%{{url_effective}}' {ph} {ok} '{pub}/de/'")
        body, url = out.rsplit("\n", 1)
        assert url == f"{pub}/de/discover" and 'href="/de/?home"' in body, url

    with subtest("old front page at /?home: magnet field, .torrent upload, the form posts to /"):
        # no open-instance banner there either (WEBTOR_EXTERNAL_AUTH): no
        # admin password on purpose (pocket-id is the login); upstream
        # would show "set an administrator password" on every page
        body = som.succeed(f"curl -sf {ph} {ok} '{pub}/?home'")
        assert "<html" in body.lower(), body[:300]
        assert "open-instance-banner" not in body, "open-instance banner rendered"
        assert "WEBTOR_EXTERNAL_AUTH=true" in env("webtor-web-ui").splitlines()
        assert 'name="resource"' in body and 'type="file"' in body and 'action="/"' in body, body[:300]
        # pasted text there: POST / reaches the app, not the landing
        # redirect (without the page's CSRF token the app refuses it
        # itself: its answer, not nginx's)
        out = som.succeed(f"curl -s -m 60 -D - -X POST {ph} {ok} -F 'resource=not a magnet' '{pub}/' || true")
        status = out.split("\r\n", 1)[0]
        assert " 302" not in status and " 307" not in status and "<center>nginx" not in out, out[:500]
        assert "location: /discover" not in out.lower(), out[:500]
        # Discover's header search (the nav's magnet field and upload) posts to / too
        body = som.succeed(f"curl -sf {ph} {ok} '{pub}/discover'")
        assert 'action="/"' in body and 'id="nav-dropzone-input"' in body, "no magnet/upload form on Discover"

    with subtest("front page: no open-instance banner on Discover (WEBTOR_EXTERNAL_AUTH)"):
        body = som.succeed(f"curl -sfL {ph} {ok} '{pub}/'")
        assert "open-instance-banner" not in body, "open-instance banner rendered"

    with subtest("front: encoded traversal and path tricks never reach the app"):
        for p in [
            f"/token/{tok}/stremio/stream/..%2f..%2fapi/v1/library",
            f"/token/{tok}/stremio/stream/%2e%2e/%2e%2e/api",
            f"/token/{tok}/stremio/meta/../../../profile/export",
            "/torrent-http-proxy/..%2Fprofile",
        ]:
            assert code(f"--path-as-is {ph} '{pub}{p}'") in ("400", "403", "307"), p
        for q in ["/api/../profile/export", "/api/%2e%2e/profile", "/api/v1/..%2fprofile"]:
            assert code(f"--path-as-is {lh} -H 'Authorization: Bearer {key}' '{lan}{q}'") in ("400", "403"), q
        for m, p in [("POST", "/profile/password"), ("POST", "/profile/delete"), ("GET", "/profile/export"), ("POST", "/profile/email"), ("POST", "/stremio/url/regenerate"), ("POST", "/stremio/url/generate")]:
            for pre in ["", "/ru", "/es", f"/token/{tok}", f"/de/token/{tok}"]:
                assert code(f"-X {m} {ph} {ok} '{pub}{pre}{p}'") == "403", (pre + p)
        assert code(f"-X POST {ph} {ok} '{pub}/profile/settings'") not in ("403", "307"), "settings refused"
        assert code(f"{ph} {ok} '{pub}/Profile/Export'") == "403"
        assert code(f"{ph} {ok} '{pub}//ru//profile/export'") == "403"
        assert code(f"{ph} {ok} '{pub}/ru/profile%2Fexport'") == "403"

    # The add-on's /resolve links are JWTs signed with SESSION_SECRET (clan
    # var webtor-session). A link signed with it but naming no torrent gets
    # past the signature check (400); any other key is 401.
    import base64, hashlib, hmac
    def b64(b):
        return base64.urlsafe_b64encode(b).rstrip(b"=").decode()
    def resolve_link(secret, claims):
        h = b64(json.dumps({"alg": "HS256", "typ": "JWT"}).encode())
        c = b64(json.dumps(claims).encode())
        sig = b64(hmac.new(secret.encode(), f"{h}.{c}".encode(), hashlib.sha256).digest())
        return f"/token/{tok}/stremio/resolve/{h}.{c}.{sig}"
    def secret():
        env = som.succeed("cat /run/test-vars/webtor-session/env").strip()
        assert env.startswith("SESSION_SECRET=") and len(env) > 40, "no session secret"
        return env.split("=", 1)[1]
    import time
    held = resolve_link(secret(), {"exp": int(time.time()) + 3 * 86400})

    with subtest("not the add-on: other token routes and bad tokens stay gated"):
        for p in [
            f"/token/{tok}/api/v1/library",
            f"/token/{tok}/stremio/manifest.json/x",
            "/token/not-a-uuid/stremio/manifest.json",
            f"/token/{tok}x/stremio/manifest.json",
        ]:
            assert code(f"{ph} '{pub}{p}'") == "307", p

    with subtest("add-on and file links: ungated on both vhosts, UI not on the LAN port"):
        for base, hh in [(pub, ph), (lan, lh)]:
            for p in [
                f"/token/{tok}/stremio/catalog/movie/webtor.json",
                f"/token/{tok}/stremio/stream/movie/tt1727587.json",
                f"/token/{tok}/stremio/meta/movie/tt1727587.json",
                "/torrent-http-proxy/08ada5a7a6183aae1e09d831df6748d566095a10/Sintel/Sintel.mp4?token=x",
            ]:
                c = code(f"{hh} '{base}{p}'")
                assert c != "307", (base, p, c)
                if c == "403":
                    # torrent-http-proxy refuses the unsigned link itself;
                    # the front's own 403 is nginx's page
                    body = som.succeed(f"curl -s {hh} '{base}{p}'")
                    assert p.startswith("/torrent-http-proxy/") and "<center>nginx" not in body, (base, p, body)
        assert code(f"{lh} {lan}/profile") == "403"
        assert code(f"{lh} {lan}/ea69e4ca8642766ba3bfa2b0267e2cc53777afb2") == "403"

    with subtest("episode request: other episodes' results dropped, the pack kept"):
        # the stub answers every id query with E01, E05, E02, the season pack
        # and S02E02; only E02 and the pack may be offered for 1:2, the
        # pack's link carrying the episode so /resolve picks its file. Of
        # what only its text search finds (UNMATCHED) the mangled S01E02
        # alone joins them, with its mkv. The first list may go out before
        # that search ends (no internet here: the lookup of the series' other
        # names fails first); its answer then serves a list a minute later.
        def episode_streams():
            out = som.succeed(f"curl -sf -m 60 {ph} '{pub}/token/{tok}/stremio/stream/series/tt2297757:1:2.json'")
            return json.loads(out)["streams"]
        mangled = "nathan.for.-you.-s-01-e-02.1080p.-web-dl"
        with som.nested("waiting for the unmatched torrent"):
            retry(lambda _: any(s["title"].startswith(mangled) for s in episode_streams()), timeout_seconds=150)
        streams = episode_streams()
        titles = sorted(s["title"].split("\n")[0] for s in streams)
        assert len(titles) == 3 and mangled in titles and any("S01E02" in t for t in titles) and any("Season 1" in t for t in titles), titles
        for s in streams:
            payload = s["url"].rsplit("/", 1)[1].split(".")[1]
            c = json.loads(base64.urlsafe_b64decode(payload + "=" * (-len(payload) % 4)))
            assert c.get("s") == 1 and c.get("e") == 2 and "idx" not in c, (s["title"], c)
            if s["title"].startswith(mangled):
                assert c.get("fn") == "Nathan.for.You.S01E02.1080p.WEB-DL.mkv", c
        q = som.succeed("cat /tmp/torznab-queries")
        assert "season=1" in q and "ep=2" in q, q
        # the pack came from the season-only twin of the id query (the
        # stub, like bitmagnet, leaves it out with ep=): bitmagnet's row
        # is provisioned with caps NULL, as on som (the log also holds the
        # vault subtest's lists, which run the same path; the pack in the
        # list above is the proof that stands alone)
        caps = som.succeed("echo \"SELECT caps IS NULL FROM torznab_indexer WHERE name = 'bitmagnet'\" | runuser -u webtor -- psql -h /run/postgresql -d webtor -tA").strip()
        assert caps == "t", caps
        twins = [l for l in q.splitlines() if "imdbid=2297757" in l and "season=1" in l and "ep=" not in l]
        assert twins, q

    with subtest("resolve: links signed with the clan var's SESSION_SECRET"):
        assert code(f"{ph} '{pub}{held}'") == "400"
        assert code(f"{ph} '{pub}{resolve_link('not-the-secret', {'exp': int(time.time()) + 3600})}'") == "401"

    with subtest("session secret: held links survive a web-ui restart"):
        som.succeed("systemctl restart webtor-web-ui.service")
        som.wait_for_unit("webtor-web-ui.service")
        som.wait_until_succeeds(f"curl -sf {lh} -H 'Authorization: Bearer {key}' {lan}/api/v1/profile", timeout=120)
        # the var file is static (test-vars runs once); the proof is the
        # held link still verifying against the restarted web-ui
        assert code(f"{ph} '{pub}{held}'") == "400"

    with subtest("resolve fix: the unit runs the patched, tested web-ui"):
        # ${webUiBin} is ./web-ui.nix (the podman path's binary, with
        # ./web-ui-resolve.patch and its regression tests in checkPhase:
        # unknown torrent stored first, store outlives a cancelled request,
        # UHD kept per resolution); eval asserts the native package is it.
        exe = som.succeed("systemctl show -P ExecStart webtor-web-ui.service")
        assert "${webtor.web-ui}/bin/web-ui" in exe, exe
        for marker in ["failed to register the torrent", "warm-up store failed", "metadata store failed, trying again"]:
            out = som.succeed(f"strings ${webUiBin}/bin/web-ui | grep -c '{marker}' || true").strip()
            assert out != "0", (marker, out)
        # the "Dub (AI)" form (./web-ui-dub.patch) is in the templates it serves
        som.succeed("grep -q 'action=\"/dub/new\"' ${webtor.web-ui}/share/web-ui/templates/partials/file.html")

    with subtest("add-on rate limit"):
        codes = som.succeed(
            f"for i in $(seq 1 120); do curl -s -o /dev/null -w '%{{http_code}}\\n' {ph} '{pub}/token/{tok}/stremio/manifest.json'; done"
        ).split()
        assert "429" in codes, codes
        assert codes[0] == "200", codes

    with subtest("S3: objects are files under the state dataset"):
        som.succeed(
            "set -a; . /run/test-vars/webtor-internal/env; set +a; echo hi > /tmp/o; "
            "aws --endpoint-url http://127.0.0.1:3367 --region us-east-1 s3 cp /tmp/o s3://posters/probe"
        )
        som.succeed("test \"$(cat /var/lib/webtor/state/storage/posters/probe)\" = hi")

    with subtest("internal ports: only webtor and root dial them"):
        for port in [3369, 3368, 3367, 3351, 3355, 3350, 3341]:
            som.fail(f"runuser -u probe -- curl -sS -m 5 http://127.0.0.1:{port}/")
            som.succeed(f"curl -s -m 5 -o /dev/null http://127.0.0.1:{port}/ || [ $? -ne 7 ]")
        # nginx (the front) dials the backend port: the LAN API worked above

    with subtest("listeners: webtor's services on loopback only, peers aside"):
        allowed = {str(x) for x in [${lib.concatMapStringsSep ", " toString (lib.attrValues (import ./native-names.nix).ports)}, 3341]}
        uid = som.succeed("id -u webtor").strip()
        lines = [l for l in som.succeed("ss -Hltnpe").splitlines() if f"uid:{uid} " in l]
        assert lines, "no webtor listeners"
        for l in lines:
            local = l.split()[3]
            hostpart, port = local.rsplit(":", 1)
            if hostpart == "127.0.0.1":
                assert port in allowed, l
            else:
                # only the BitTorrent clients' peer listeners leave loopback
                assert "torrent-web-se" in l or "magnet2torrent" in l, l

    with subtest("Discover in a browser: watchlist, IMDb-rating sort, Back after Save to Vault"):
        # ./web-ui-discover.patch. The shared account's watchlist: 3 films
        # and 6 series, newest first as listed, no metadata rows (som has
        # no TMDB/OMDB keys: upstream's list was empty while the badge said 9)
        rows = [("movie", "tt0000101"), ("movie", "tt0000102"), ("movie", "tt0000103"),
                ("series", "tt2297757"), ("series", "tt0000201"), ("series", "tt0000202"),
                ("series", "tt0000203"), ("series", "tt0000204"), ("series", "tt0000205")]
        usertab = chr(34) + "user" + chr(34)
        sql = "".join(
            f"INSERT INTO {t}_watchlist (user_id, video_id, source, created_at) "
            f"SELECT user_id, '{v}', 'catalog', now() - interval '{len(rows) - n} minutes' FROM {usertab} WHERE email = 'admin'; "
            for n, (t, v) in enumerate(rows))
        sql += "SELECT (SELECT count(*) FROM movie_metadata) + (SELECT count(*) FROM series_metadata);"
        b = base64.b64encode(sql.encode()).decode()
        out = som.succeed(f"echo {b} | base64 -d | runuser -u webtor -- psql -h /run/postgresql -d webtor -v ON_ERROR_STOP=1 -qtA")
        assert out.strip().splitlines()[-1] == "0", out
        wl = json.loads(som.succeed(f"curl -sf {ph} {ok} '{pub}/discover/watchlist'"))
        assert sorted(i["video_id"] for i in wl["items"]) == sorted(v for _, v in rows), wl
        # the torrent the stream list offers, stored through the API
        ih = som.succeed("${pkgs.python3}/bin/python3 ${mkTorrent} /tmp/ep.torrent").strip()
        out = som.succeed(f"curl -sf -m 120 {lh} -H 'Authorization: Bearer {key}' -H 'Content-Type: application/x-bittorrent' --data-binary @/tmp/ep.torrent {lan}/api/v1/resource")
        assert ih in out, out
        som.succeed("mkdir -p /tmp/discover-shots")
        rc, out = som.execute(
            "PLAYWRIGHT_BROWSERS_PATH=${browsers} PLAYWRIGHT_SKIP_VALIDATE_HOST_REQUIREMENTS=true HOME=/tmp "
            f"timeout 600 ${browserPython}/bin/python3 ${./discover-browser-test.py} {ih} /tmp/discover-shots 2>&1"
        )
        print(out)
        for shot in som.succeed("ls /tmp/discover-shots").split():
            png = som.succeed(f"base64 -w0 /tmp/discover-shots/{shot}")
            (som.out_dir / shot).write_bytes(base64.b64decode(png))
        assert rc == 0 and "DISCOVER-BROWSER ALL OK" in out, out[-3000:]

    # (outside, so that a later section alone has them: hyperhermes/lib/vm-test)
    import re, time
    api = f"{lh} -H 'Authorization: Bearer {key}'"
    def dbq(db, q):
        b = base64.b64encode(q.encode()).decode()
        return som.succeed(f"echo {b} | base64 -d | runuser -u webtor -- psql -h /run/postgresql -d {db} -v ON_ERROR_STOP=1 -qtA").strip()
    def run(unit):
        # by cursor: a finished unit is unloaded with its InvocationID
        cur = som.succeed("journalctl --sync; journalctl -n 0 --show-cursor | sed -n 's/^-- cursor: //p'").strip()
        som.succeed(f"systemctl start --wait {unit}; journalctl --sync")
        return som.succeed(f"journalctl -o cat --no-pager -u {unit} --after-cursor='{cur}'")
    def state():
        return json.loads(som.succeed("cat /var/lib/webtor-vault-gc/state.json"))
    def put(st):
        b = base64.b64encode(json.dumps(st).encode()).decode()
        som.succeed(f"echo {b} | base64 -d > /var/lib/webtor-vault-gc/state.json")
    def vault():
        return json.loads(som.succeed(f"curl -sf {api} {lan}/api/v1/vault"))
    def metric(name):
        return float(som.succeed(f"grep '^webtor_vault_gc_{name} ' /run/webtor-vault-gc/webtor-vault-gc.prom").split()[1])
    bucket = "/var/lib/webtor/state/storage/vault"
    # the first look makes the account's points; no pledge is taken before
    vault()

    with subtest("vault cleaner: one film goes, the others stay"):
        films = {n: (h, s) for n, h, s in (l.split() for l in som.succeed("${pkgs.python3}/bin/python3 ${mkFilms}").splitlines())}
        som.succeed("systemd-run --unit=web-seed --working-directory=/srv/seed ${lib.getExe pkgs.webfs} -F -p 3334 -i 127.0.0.1 -r /srv/seed")
        som.wait_for_open_port(3334)
        for n, (h, _) in films.items():
            som.succeed(f"curl -sf -m 120 {api} -H 'Content-Type: application/x-bittorrent' --data-binary @/srv/{n}.torrent {lan}/api/v1/resource")
            som.succeed(f"curl -sf -m 120 {api} -H 'Content-Type: application/json' -d '{{\"resource_id\":\"{h}\"}}' {lan}/api/v1/vault/pledges")
        for h, _ in films.values():
            som.wait_until_succeeds(f"curl -sf {api} {lan}/api/v1/vault/pledges/{h} | jq -e .vaulted", timeout=300)
        def pledged():
            # the browser subtest above left a pledge of its own
            have = {p["resource_id"] for p in vault()["pledges"]}
            return {n for n, (h, _) in films.items() if h in have}
        ids = ", ".join(f"'{h}'" for h, _ in films.values())
        def objects():
            """{film: sha256 of its object}, through vault's own tables."""
            rows = dbq("webtor_vault", "SELECT resource_id, file_hash FROM resource_file")
            keys = dict(r.split("|") for r in rows.splitlines())
            return {n: som.succeed(f"sha256sum {bucket}/{keys[h]}").split()[0] for n, (h, _) in films.items() if h in keys}
        assert objects() == {n: s for n, (_, s) in films.items()}, objects()
        som.succeed(f"echo keep > {bucket}/../beside; echo keep > /srv/other")
        assert vault()["points"]["funded"] > 0

        # ./web-ui-vault-files.patch: the stored files one by one, each link
        # opens its file; a torrent that is not complete yet lists the files
        # the vault service has
        # (asked as ../nuvio-addon does, at Webtor's own port)
        web = "http://127.0.0.1:3341"
        vf = f"{web}/token/{tok}/stremio/vault/files.json"
        def stored_files():
            r = json.loads(som.succeed(f"curl -sf {ph} '{vf}'"))
            assert r["failed"] == [], r
            return {f["hash"]: f for f in r["files"]}
        sf = stored_files()
        assert sf.keys() == {h for h, _ in films.values()}, sf
        for n, (h, digest) in films.items():
            u = sf[h]["url"].replace("https://${host}", pub)
            loc = som.succeed(f"curl -s -o /dev/null -w '%{{redirect_url}}' {ph} '{u}'").strip()
            assert "/torrent-http-proxy/" in loc and loc.split("?")[0].endswith(sf[h]["file"]), (n, loc)
        one = films["played"][0]
        dbq("webtor", f"UPDATE vault.resource SET vaulted = false WHERE resource_id = '{one}'")
        assert one in stored_files()
        dbq("webtor_vault", f"UPDATE file SET status = 1 WHERE hash = (SELECT file_hash FROM resource_file WHERE resource_id = '{one}')")
        assert stored_files().keys() == sf.keys() - {one}
        dbq("webtor_vault", f"UPDATE file SET status = 2 WHERE hash = (SELECT file_hash FROM resource_file WHERE resource_id = '{one}')")
        dbq("webtor", f"UPDATE vault.resource SET vaulted = true WHERE resource_id = '{one}'")
        assert code(f"{ph} '{web}/token/00000000-0000-4000-8000-000000000000/stremio/vault/files.json'") in ("401", "403")
        assert code(f"{ph} '{pub}/token/{tok}/stremio/vault/files.json'") == "307", "not past the login's gate"

        # the first tick: every film counts from now; then a month passes.
        # One journal file is not readable for the unit, as one that journald
        # archived on the first boot before tmpfiles set the group
        journals = "/var/log/journal/$(cat /etc/machine-id)"
        som.succeed(f"install -m 0600 -g root /dev/null {journals}/user-6.journal")
        run("webtor-vault-gc-track.service")
        assert metric("items") == 3 and metric("due_items") == 0 and metric("record_restarts_total") == 0, state()
        # the journal files the record needs are linked
        def kept(name):
            return som.succeed(f"stat -c %i {journals}/{name}").strip() + ".journal" in som.succeed("ls /var/log/webtor-vault-gc-journal").split()
        assert all(kept(n) for n in ("system.journal", "user-1227.journal", "user-1234.journal")) and not kept("user-6.journal")
        DAY = 86400
        def age(st, **days):
            st["clock"] = st["proven"] = st["last_play"] = 100.0 * DAY
            for n, d in days.items():
                st["films"][films[n][0]].update(since=(100 - d) * DAY, notices=[97.0 * DAY, 98.0 * DAY, 99.0 * DAY])
            st["films"][films["young"][0]]["notices"] = []
            return st
        put(age(state(), played=31, old=31, young=29))

        # played: the file, as a player gets it, 40 MB within a second
        h = films["played"][0]
        cid = som.succeed(f"curl -sf {api} {lan}/api/v1/resource/{h}/list | jq -r '.items[] | select(.type == \"file\") | .id'").strip()
        url = som.succeed(f"curl -sf {api} '{lan}/api/v1/resource/{h}/export/{cid}?output=download' | jq -r .exports.download.url").strip()
        path = "/torrent-http-proxy/" + url.split("/torrent-http-proxy/", 1)[1]
        som.succeed(f"curl -sf {ph} '{pub}{path}' | sha256sum | grep -q {films['played'][1]}")
        run("webtor-vault-gc-track.service")
        assert metric("due_items") == 1, state()
        assert "due today: 1" in run("webtor-vault-gc-dry-run.service")

        # Webtor stopped: nothing changes, the unit fails
        before = state()
        som.succeed("systemctl stop webtor-web-ui.service")
        def grace(seconds):
            som.succeed("mkdir -p /run/systemd/system/webtor-vault-gc-track.service.d; "
                        f"printf '[Service]\nEnvironment=VAULT_GC_BOOT_GRACE={seconds}\n' "
                        "> /run/systemd/system/webtor-vault-gc-track.service.d/grace.conf; systemctl daemon-reload")
        # ... but not right after a boot
        grace(10**6)
        out = run("webtor-vault-gc-track.service")
        assert "not tracked yet, the host has just booted" in out and state() == before, out
        grace(1)
        som.fail("systemctl start --wait webtor-vault-gc-track.service")
        assert state() == before
        som.succeed("rm -r /run/systemd/system/webtor-vault-gc-track.service.d; systemctl daemon-reload")
        som.succeed("systemctl reset-failed; systemctl start webtor-web-ui.service webtor-nginx.service webtor-provision.service")
        som.wait_until_succeeds(f"curl -sf {api} {lan}/api/v1/vault", timeout=120)

        # lines lost before they were read: all clocks start again, no removal
        ready = state()
        put(ready | {"cursors": {u: re.sub("s=[0-9a-f]+", "s=" + "0" * 32, c) for u, c in ready["cursors"].items()}})
        out = run("webtor-vault-gc.service")
        assert "nothing more removed: the record had a gap" in out, out
        assert pledged() == films.keys() and state()["gc"]["ok"] is False
        run("webtor-vault-gc-track.service")
        assert metric("ok") == 0 and metric("due_items") == 0

        # a journal file journalctl leaves out may have held a playback: a gap,
        # once each, though journalctl names only one of those damaged alike;
        # the last one is not readable for the unit
        gaps = metric("record_restarts_total")
        for n in (1, 2, 3, 4):
            som.succeed(f"head -c 8192 /dev/zero > {journals}/user-{10 + n}.journal")
            if n == 4:
                som.succeed(f"chmod 0600 {journals}/user-14.journal")
            for _ in range(2):
                run("webtor-vault-gc-track.service")
                assert metric("record_restarts_total") == gaps + n, state()

        # a broken state file: the same
        som.succeed("echo '{' > /var/lib/webtor-vault-gc/state.json")
        out = run("webtor-vault-gc.service")
        assert "nothing more removed" in out and pledged() == films.keys(), out

        # the units see no film and no other data
        som.succeed("mkdir -p /vault/photos; echo keep > /vault/photos/p; chmod -R a+rwX /vault")
        som.succeed("mkdir -p /run/systemd/system/webtor-vault-gc-dry-run.service.d; printf '[Service]\nExecStart=\nExecStart=${pkgs.coreutils}/bin/ls -A / /var/lib /etc /run\n' "
                    "> /run/systemd/system/webtor-vault-gc-dry-run.service.d/x.conf; systemctl daemon-reload")
        out = run("webtor-vault-gc-dry-run.service")
        for u in ("webtor-vault-gc-dry-run", "webtor-vault-gc", "webtor-vault-gc-track"):
            o = som.succeed(f"systemctl show -p ProtectSystem,TemporaryFileSystem {u}").split()
            assert "ProtectSystem=no" in o and "TemporaryFileSystem=/:ro" in o, (u, o)
        assert "machine-id" in out and "passwd" not in out and "test-vars" not in out and "postgresql" not in out, out
        assert "nix" in out and "vault\n" not in out and "webtor\n" not in out and "srv" not in out, out
        som.succeed("rm -r /run/systemd/system/webtor-vault-gc-dry-run.service.d; systemctl daemon-reload")

        # all in order: `old` goes, its points return
        put(ready | {"cursors": state()["cursors"]})
        funded = vault()["points"]["funded"]
        out = run("webtor-vault-gc.service")
        assert f"removed {films['old'][0]} size=" in out and out.count("removed ") == 1, out
        v = vault()
        assert pledged() == {"played", "young"}, v
        assert v["points"]["funded"] < funded, v
        run("webtor-vault-gc-track.service")
        assert metric("removed_items") == 1 and metric("removed_bytes") >= 40 * 2**20 and metric("ok") == 1
        # still listed, so that nuvio-addon can say it was opened
        def listed():
            return {m["id"] for ct in ("movie", "series") for m in catalog(ct)["metas"]}
        assert {"wtv:" + h for h, _ in films.values()} <= listed(), listed()

        # opened again before the reaper: pledged again, its clock goes on
        som.succeed(f"curl -sf {ph} -r 0-99 '{pub}{path}' -o /dev/null")
        o = films["old"][0]
        ocid = som.succeed(f"curl -sf {api} {lan}/api/v1/resource/{o}/list | jq -r '.items[] | select(.type == \"file\") | .id'").strip()
        ourl = som.succeed(f"curl -sf {api} '{lan}/api/v1/resource/{o}/export/{ocid}?output=download' | jq -r .exports.download.url").strip()
        opath = "/torrent-http-proxy/" + ourl.split("/torrent-http-proxy/", 1)[1]
        som.succeed(f"curl -sf {ph} -r 0-99 '{pub}{opath}' -o /dev/null")
        run("webtor-vault-gc-track.service")
        assert pledged() == films.keys() and vault()["points"]["funded"] == funded, vault()
        run("webtor-job-vault-reap.service")
        assert objects().keys() == films.keys()
        st = state()
        assert st["clock"] - st["films"][o]["since"] > 30 * DAY, st
        assert "removed " not in run("webtor-vault-gc.service")    # in use for 12 h
        st = state()
        put(st | {"touched": {}})
        assert f"removed {o} size=" in run("webtor-vault-gc.service")
        run("webtor-vault-gc-track.service")
        assert metric("removed_items") == 1    # the kept one no longer counts

        # lines lost after the release: it may be playing, so it is pledged again
        lost = state()
        put(lost | {"cursors": {u: re.sub("s=[0-9a-f]+", "s=" + "0" * 32, c) for u, c in lost["cursors"].items()}})
        run("webtor-vault-gc-track.service")
        assert pledged() == films.keys() and metric("removed_items") == 0, state()
        run("webtor-job-vault-reap.service")
        assert objects().keys() == films.keys()
        put(st | {"touched": {}, "cursors": state()["cursors"]})
        assert f"removed {o} size=" in run("webtor-vault-gc.service")
        run("webtor-vault-gc-track.service")
        assert metric("removed_items") == 1

        # the last look: opened again, but the run hangs and is killed, then
        # Webtor is down. systemd goes on by itself until the film is back,
        # before the reaper comes
        released = state()
        x = released["leaving"][o]
        put(released | {"leaving": {o: x | {"at": x["at"] - 23.2 * 3600, "clock": x["clock"] - 23.2 * 3600}}})
        som.succeed(f"curl -sf {ph} -r 0-99 '{pub}{opath}' -o /dev/null")
        som.succeed("systemctl kill -s STOP webtor-web-ui.service; systemctl start --no-block webtor-vault-gc-track.service")
        som.wait_until_succeeds("[ $(systemctl show -P MainPID webtor-vault-gc-track.service) != 0 ]", timeout=30)
        time.sleep(1)
        som.succeed("systemctl kill -s KILL webtor-vault-gc-track.service")
        som.wait_until_succeeds("[ $(systemctl show -P NRestarts webtor-vault-gc-track.service) -ge 1 ]", timeout=60)
        som.succeed("systemctl kill -s CONT webtor-web-ui.service; systemctl stop webtor-vault-gc-track.service webtor-web-ui.service")
        grace(10**6)        # no waiting for Webtor: it fails at once
        som.succeed("systemctl start --no-block webtor-vault-gc-track.service")
        som.wait_until_succeeds("[ $(systemctl show -P NRestarts webtor-vault-gc-track.service) -ge 2 ]", timeout=90)
        som.succeed("rm -r /run/systemd/system/webtor-vault-gc-track.service.d; systemctl daemon-reload")
        som.succeed("systemctl start webtor-web-ui.service webtor-nginx.service webtor-provision.service")
        som.wait_until_succeeds(f"curl -sf {api} {lan}/api/v1/vault/pledges/{o}", timeout=180)
        som.wait_until_succeeds("[ $(systemctl show -P ActiveState webtor-vault-gc-track.service) = inactive ]", timeout=180)
        assert pledged() == films.keys() and metric("ok") == 1, state()
        dbq("webtor", "UPDATE vault.resource SET expired_at = expired_at - interval '25 hours' WHERE expired")
        run("webtor-job-vault-reap.service")
        assert objects().keys() == films.keys()
        put(st | {"touched": {}, "cursors": state()["cursors"]})
        assert f"removed {o} size=" in run("webtor-vault-gc.service")
        run("webtor-vault-gc-track.service")
        assert metric("removed_items") == 1

        # Webtor's reaper takes it after a day, not before
        run("webtor-job-vault-reap.service")
        assert objects().keys() == films.keys()
        assert dbq("webtor", f"SELECT count(*) FROM vault.resource WHERE resource_id IN ({ids})") == "3"
        dbq("webtor", "UPDATE vault.resource SET expired_at = expired_at - interval '25 hours' WHERE expired")
        run("webtor-job-vault-reap.service")
        som.wait_until_succeeds(f"[ $(find {bucket} -maxdepth 1 -type f | wc -l) = 2 ]", timeout=120)
        # the vault service deletes the object first, its resource row last
        for _ in range(60):
            if dbq("webtor_vault", f"SELECT count(*) FROM resource WHERE resource_id IN ({ids})") == "2":
                break
            time.sleep(1)
        assert objects() == {n: films[n][1] for n in ("played", "young")}, objects()
        assert dbq("webtor", f"SELECT count(*) FROM vault.resource WHERE resource_id IN ({ids})") == "2"
        assert dbq("webtor_vault", f"SELECT count(*) FROM resource WHERE resource_id IN ({ids})") == "2"
        assert dbq("webtor_vault", f"SELECT count(*) FROM file WHERE total_size = {40 * 2**20}") == "2"
        som.succeed(f"for f in {bucket}/../beside /srv/other /vault/photos/p; do grep -qx keep $f || exit 1; done")

        assert "wtv:" + films["old"][0] not in listed(), listed()

        # it can be stored again
        som.succeed(f"curl -sf {api} -H 'Content-Type: application/json' -d '{{\"resource_id\":\"{films['old'][0]}\"}}' {lan}/api/v1/vault/pledges")
        som.wait_until_succeeds(f"curl -sf {api} {lan}/api/v1/vault/pledges/{films['old'][0]} | jq -e .vaulted", timeout=300)
        assert objects() == {n: s for n, (_, s) in films.items()}
        run("webtor-vault-gc-track.service")
        st = state()
        assert st["clock"] - st["films"][films["old"][0]]["since"] < 60, st
        assert "admin" not in json.dumps(st), st
        assert not any(f"{n}.mkv" in json.dumps(st) for n in films), st

        # opened in Nuvio, played from elsewhere: only nuvio-addon's line
        for f in st["films"].values():
            f["since"] = st["clock"] - 31 * DAY
        put(st)
        som.succeed(f"echo opened infohash={films['old'][0]} > /run/opened; systemctl start nuvio-addon")
        run("webtor-vault-gc-track.service")
        st = state()
        idle = {n: st["clock"] - st["films"][h]["since"] for n, (h, _) in films.items()}
        assert idle["old"] < 60 and min(idle["played"], idle["young"]) > 30 * DAY, idle

        # journald deletes files, the lowest first number first. First a
        # flood by another service: all archived files go, and that is no gap
        def archived():
            """{first number: name} of journald's archived files."""
            return {int(n.rsplit("-", 2)[1], 16): n for n in som.succeed(f"ls {journals}").split() if n.endswith(".journal") and "@" in n}
        def flood():
            before = set(archived().values())
            while len({n for n in archived().values() if n.startswith("system@")} - before) < 3:
                som.succeed("head -c 6000000 /dev/urandom | base64 -w 1000 | systemd-cat -t flood; journalctl --sync")
        def opened(film):
            som.succeed(f"echo opened infohash={films[film][0]} > /run/opened; systemctl start nuvio-addon; journalctl --sync")
        def unplayed(film):
            return (lambda st: st["clock"] - st["films"][films[film][0]]["since"])(state())
        som.succeed("mkdir -p /run/systemd/journald.conf.d; printf '[Journal]\nSystemMaxFileSize=4M\n' > /run/systemd/journald.conf.d/x.conf; systemctl restart systemd-journald")
        gaps = metric("record_restarts_total")
        flood()
        som.succeed("journalctl --sync; journalctl --vacuum-files=1")
        assert not archived(), archived()
        run("webtor-vault-gc-track.service")
        assert metric("record_restarts_total") == gaps and unplayed("young") > 30 * DAY, state()

        # all files rotated at once (a clock set back does that): the quiet
        # unit's goes first, with a line nobody has read
        flood()
        run("webtor-vault-gc-track.service")
        opened("young")
        som.succeed("journalctl --rotate; journalctl --sync")
        files = archived()
        own = max(n for n, name in files.items() if name.startswith("user-1234@"))
        assert max(files) > own, files
        left = len(som.succeed(f"ls {journals}").split()) - sum(n <= own for n in files)
        som.succeed(f"journalctl --vacuum-files={left}")
        assert files[own] not in archived().values() and max(files) in archived(), (files, archived())
        run("webtor-vault-gc-track.service")
        assert metric("record_restarts_total") == gaps and unplayed("young") < 60 and unplayed("played") > 30 * DAY, state()

        # a file that came and went between two runs: a gap
        run("webtor-vault-gc-track.service")
        som.succeed("journalctl --rotate")
        opened("played")
        som.succeed("journalctl --rotate; journalctl --vacuum-files=1")
        run("webtor-vault-gc-track.service")
        assert metric("record_restarts_total") > gaps and unplayed("played") < 60, state()
        som.succeed("rm /run/systemd/journald.conf.d/x.conf; systemctl restart systemd-journald")

    with subtest("vault: a pack whose first file is not to be had"):
        ph_, *sums = som.succeed("${pkgs.python3}/bin/python3 ${mkPack} ${mkFilms}").split()
        def peer(n):
            som.succeed(f"systemd-run --unit=pack-peer{n} ${pkgs.python3}/bin/python3 ${packPeer} {ph_}")
            som.wait_for_open_port(3336)
        peer(1)
        som.succeed(f"curl -sf -m 120 {api} -H 'Content-Type: application/x-bittorrent' --data-binary @/srv/pack.torrent {lan}/api/v1/resource")
        som.succeed(f"curl -sf -m 120 {api} -H 'Content-Type: application/json' -d '{{\"resource_id\":\"{ph_}\"}}' {lan}/api/v1/vault/pledges")
        def pack():
            """{file: sha256 of its object} of the pack."""
            rows = dbq("webtor_vault", f"SELECT path, file_hash FROM resource_file WHERE resource_id = '{ph_}'")
            return {p.rsplit("/", 1)[1]: som.succeed(f"sha256sum {bucket}/{k}").split()[0] for p, k in (r.split("|") for r in rows.splitlines())}
        def pstatus():
            return dbq("webtor_vault", f"SELECT status FROM resource WHERE resource_id = '{ph_}'")
        # (the browser subtest's pledge is in this log, too)
        som.wait_until_succeeds(f"journalctl -u webtor-vault --no-pager | grep 'store incomplete, the rest is tried again later' | grep -q 'id={ph_}'", timeout=900)
        print(som.succeed("journalctl -u webtor-vault --no-pager -o cat | grep -E 'set aside|incomplete' | tail -20"))
        som.succeed(f"journalctl -u webtor-vault --no-pager -o cat | grep 'set aside: nobody offers some of its pieces' | grep 'id={ph_}' | grep -q 'e1.mkv'")
        assert pack() == {"e2.mkv": sums[1], "e3.mkv": sums[2]}, pack()
        assert pstatus() == "3", pstatus()
        assert dbq("webtor_vault", f"SELECT files_total, files_missing, files_failed, retry_at > now() FROM resource_partial WHERE resource_id = '{ph_}'") == "3|1|0|t"
        pl = json.loads(som.succeed(f"curl -sf {api} {lan}/api/v1/vault/pledges/{ph_}"))
        assert pl["vaulted"] is False and pl["status"] == "failed" and 0 < pl["progress"] < 100, pl

        # a stored file comes from the vault's copy: the peer is gone, and
        # so is the seeder's cache
        cache = next(l.split("=", 1)[1] for l in env("webtor-torrent-web-seeder").splitlines() if l.startswith("DATA_DIR="))
        som.succeed("systemctl stop pack-peer1 webtor-torrent-web-seeder")
        gone = som.succeed(f"find {cache} -type d -name {ph_} -not -path '*/vault/*' -print -prune").split()
        assert gone, "the seeder's cache was not found"
        som.succeed("rm -rf " + " ".join(gone) + "; systemctl start webtor-torrent-web-seeder")
        items = json.loads(som.succeed(f"curl -sf {api} '{lan}/api/v1/resource/{ph_}/list?limit=100'"))["items"]
        e2 = next(i for i in items if i["path"].endswith("e2.mkv"))["id"]
        url = json.loads(som.succeed(f"curl -sf {api} '{lan}/api/v1/resource/{ph_}/export/{e2}?output=download'"))["exports"]["download"]["url"]
        path = "/torrent-http-proxy/" + url.split("/torrent-http-proxy/", 1)[1]
        assert som.succeed(f"curl -sfL -m 60 {ph} '{pub}{path}' | sha256sum").split()[0] == sums[1]

        # past the transfer timeout the reaper leaves it alone
        dbq("webtor", f"UPDATE vault.resource SET funded_at = now() - interval '30 days' WHERE resource_id = '{ph_}'")
        assert "partly stored, kept" in run("webtor-job-vault-reap.service")
        assert dbq("webtor", f"SELECT count(*) FROM vault.pledge WHERE resource_id = '{ph_}'") == "1"
        # and the cleaner does not count it among the stored films
        run("webtor-vault-gc-track.service")
        assert ph_ not in state()["films"]

        # the missing pieces appear: the next run completes it, without
        # touching what is stored
        before = som.succeed(f"cd {bucket} && stat -c '%n %i %Y' *")
        som.succeed("touch /srv/pack.whole")
        peer(2)
        dbq("webtor_vault", f"ALTER TABLE resource DISABLE TRIGGER USER; UPDATE resource SET updated_at = now() - interval '1 hour' WHERE resource_id = '{ph_}'; "
            f"ALTER TABLE resource ENABLE TRIGGER USER; UPDATE resource_partial SET retry_at = now() WHERE resource_id = '{ph_}'")
        som.wait_until_succeeds(f"curl -sf {api} {lan}/api/v1/vault/pledges/{ph_} | jq -e .vaulted", timeout=900)
        assert pack() == {f"e{n}.mkv": s for n, s in enumerate(sums, 1)}, pack()
        assert all(l in som.succeed(f"cd {bucket} && stat -c '%n %i %Y' *") for l in before.splitlines())
        som.succeed("systemctl stop pack-peer2")

    with subtest("answer gate: another uid's listener on a gated port gets no handshake"):
        som.succeed("systemctl stop webtor-redis.service")
        # backlog 0: SYN cookies, the SYN-ACK without a socket
        som.succeed(
            "systemd-run --uid=probe --unit=hijack ${pkgs.python3}/bin/python3 -c "
            "'import socket,time; s=socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); "
            "s.bind((\"127.0.0.1\", 3369)); s.listen(0); time.sleep(600)'"
        )
        som.wait_until_succeeds("ss -Hltn | grep -q '127.0.0.1:3369 '")
        som.fail("runuser -u webtor -- timeout 8 ${pkgs.python3}/bin/python3 -c "
                 "'import socket; socket.create_connection((\"127.0.0.1\", 3369), 5)'")
        som.succeed("systemctl stop hijack.service; systemctl start webtor-redis.service")
        # postgres' port: only postgres answers (here: it does)
        som.succeed("runuser -u webtor -- ${pkgs.python3}/bin/python3 -c "
                    "'import socket; socket.create_connection((\"127.0.0.1\", 5432), 5)'")

    with subtest("database: other roles cannot connect"):
        # peer auth as uid probe works (its own database connects), webtor's
        # is refused by the missing CONNECT
        som.succeed("echo 'CREATE ROLE probe LOGIN; CREATE DATABASE probe OWNER probe' | runuser -u postgres -- psql -q")
        som.succeed("runuser -u probe -- psql -h /run/postgresql -d probe -c 'SELECT 1'")
        out = som.fail("runuser -u probe -- psql -h /run/postgresql -d webtor -c 'SELECT 1' 2>&1")
        assert "permission denied" in out, out

    with subtest("egress: uid webtor reaches its own services, nothing else on loopback"):
        som.succeed("runuser -u webtor -- curl -s -m 5 -o /dev/null http://127.0.0.1:3351/")
        som.fail("runuser -u webtor -- curl -sS -m 5 http://127.0.0.1:631/")
        som.fail("runuser -u webtor -- curl -sS -m 5 http://127.0.0.1:${toString publicPort}/")
  '';
}
