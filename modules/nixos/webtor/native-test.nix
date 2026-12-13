# The native Webtor (./native.nix, `hyper.webtor.native`) in a VM
# (checks.x86_64-linux.webtor-native): ./default.nix with som's shape
# (public name, Torznab indexer, an agent), the real services built from
# source on the VM's postgres, the clan vars made by their generator
# scripts; mullvad-egress, lan-front's oauth2-proxy and ZFS are stubbed (a
# directory per dataset, the gate a stub on its socket, the tunnel an
# interface that exists). No internet: no torrent is fetched.
# Covered: every service unit comes up (web-ui migrates its schema, vault
# its own, NATS has the stream and its four consumers); webtor-provision
# writes the agents' key, the add-on token and the Torznab row; the API
# answers the agents' key through the LAN port and refuses a wrong one;
# the add-on manifest answers through the public vhost without a login
# and gets the catalogs' name; the app is behind the gate (307), the
# account routes are 403, the LAN port serves no UI (403) (./test.nix's
# front checks, here against the real app); the S3 store keeps an object
# as a file under stateDir/storage; the backup dump has both databases;
# another uid cannot dial the internal ports (redis, NATS, S3, rest-api,
# torrent-http-proxy, web-ui) nor the backend port; the egress table lets
# uid webtor reach its own services and nothing else on loopback.
# Not covered (live only): the Mullvad tunnel, real torrents, playback.
{ pkgs }:
let
  inherit (pkgs) lib;
  publicPort = 8443;
  host = "webtor.example";
  stubs = import ../lan-front/test-stubs.nix { inherit pkgs; };
  # minimal stand-ins for options ./default.nix sets on other modules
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
                        options.restartUnits = lib.mkOption {
                          type = lib.types.listOf lib.types.str;
                          default = [ ];
                        };
                      }
                    )
                  );
                };
              }
            )
          );
        };
        clan.core.state = lib.mkOption { type = lib.types.anything; };
        hyper.mullvadEgress = {
          crawler = lib.mkOption { default = "crawler"; };
          tunnels = lib.mkOption {
            type = lib.types.attrsOf (
              lib.types.submodule {
                options = {
                  interface = lib.mkOption { default = "wg-mv-crawler"; };
                  users = lib.mkOption { type = lib.types.listOf lib.types.str; default = [ ]; };
                  restartOnExitChange = lib.mkOption { type = lib.types.listOf lib.types.str; default = [ ]; };
                };
              }
            );
            default = { };
          };
          dns.services = lib.mkOption { type = lib.types.listOf lib.types.str; default = [ ]; };
        };
        hyper.infraSpace = {
          hermes = lib.mkOption { default = false; };
          guestModules = lib.mkOption { type = lib.types.anything; };
        };
        services.hyperhermes.skillDirs = lib.mkOption { type = lib.types.anything; };
        services.hyperhermes.agents = lib.mkOption { type = lib.types.anything; };
        hyper.lanFront.sites = lib.mkOption { type = lib.types.anything; };
        boot.zfs.package = lib.mkOption { default = pkgs.coreutils; };
      };
    };
in
pkgs.testers.runNixOSTest {
  name = "webtor-native";
  globalTimeout = 1800;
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
          loopbackPorts = [ 3333 ];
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
        inherit (vhosts) virtualHosts;
      };
      systemd.services.stub-oauth2 = (stubs.services { backendPort = 1; }).stub-oauth2;
      users.users.probe = {
        isNormalUser = true;
        uid = 1500;
      };
      environment.systemPackages = [
        pkgs.curl
        pkgs.jq
        pkgs.natscli
        pkgs.awscli2
        config.services.postgresql.finalPackage
      ];
    };

  testScript = ''
    import json
    som.wait_for_unit("test-vars.service")
    som.wait_for_unit("nginx.service")
    for u in ["webtor-redis", "webtor-nats", "webtor-s3", "webtor-db", "webtor-torrent-store",
              "webtor-magnet2torrent", "webtor-torrent-web-seeder", "webtor-torrent-web-seeder-cleaner",
              "webtor-torrent-http-proxy", "webtor-content-transcoder", "webtor-content-prober",
              "webtor-torrent-archiver", "webtor-srt2vtt", "webtor-external-proxy", "webtor-rest-api",
              "webtor-vault", "webtor-web-ui", "webtor-nginx"]:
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

    with subtest("NATS: stream common and the four consumers"):
        out = som.succeed("nats -s nats://127.0.0.1:3368 consumer ls common -n")
        for c in ["web-ui-resource-vaulted", "web-ui-resource-banned", "web-ui-user-updated", "vault-resource-banned"]:
            assert c in out, out

    with subtest("provision: tokens and Torznab rows in the app's database"):
        q = "SELECT name, scope FROM access_token ORDER BY name"
        out = som.succeed(f"echo \"{q}\" | runuser -u webtor -- psql -h /run/postgresql -d webtor -tA")
        assert "hermes-agents|{api:read,api:write}" in out and "stremio|{stremio:read}" in out, out
        out = som.succeed("echo 'SELECT name, url, enabled FROM torznab_indexer' | runuser -u webtor -- psql -h /run/postgresql -d webtor -tA")
        assert out.strip() == "bitmagnet|http://127.0.0.1:3333/torznab/api|t", out
        out = som.succeed("echo 'SELECT count(*) FROM gopg_migrations' | runuser -u webtor -- psql -h /run/postgresql -d webtor_vault -tA")
        assert int(out.strip()) > 0, out

    with subtest("API: the agents' key through the LAN port"):
        out = som.succeed(f"curl -sf {lh} -H 'Authorization: Bearer {key}' {lan}/api/v1/profile")
        assert json.loads(out), out
        assert code(f"{lh} -H 'Authorization: Bearer 00000000-0000-4000-8000-000000000000' {lan}/api/v1/profile") in ("401", "403"), "bad key accepted"

    with subtest("add-on manifest: ungated on both vhosts, catalogs named"):
        for base, hh in [(pub, ph), (lan, lh)]:
            m = json.loads(som.succeed(f"curl -sf {hh} '{base}/token/{tok}/stremio/manifest.json'"))
            assert all(c.get("name") == "Webtor" for c in m["catalogs"]), m

    with subtest("front: app gated, account routes refused, no UI on the LAN port"):
        out = som.succeed(f"curl -s -o /dev/null -w '%{{http_code}} %{{redirect_url}}' {ph} '{pub}/'")
        assert out.startswith("307 https://${host}/oauth2/start"), out
        assert code(f"{ph} {ok} '{pub}/'") == "200"
        assert code(f"-X POST {ph} {ok} '{pub}/profile/password'") == "403"
        assert code(f"{ph} {ok} '{pub}/profile/export'") == "403"
        assert code(f"{lh} {lan}/") == "403"

    with subtest("S3: objects are files under the state dataset"):
        som.succeed(
            "set -a; . /run/test-vars/webtor-internal/env; set +a; echo hi > /tmp/o; "
            "aws --endpoint-url http://127.0.0.1:3367 --region us-east-1 s3 cp /tmp/o s3://posters/probe"
        )
        som.succeed("test \"$(cat /var/lib/webtor/state/storage/posters/probe)\" = hi")

    with subtest("backup dump: both databases"):
        som.succeed("systemctl start webtor-pgdump.service")
        som.succeed("test -s /var/lib/webtor/state/dump/webtor.pgdump && test -s /var/lib/webtor/state/dump/webtor_vault.pgdump")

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
