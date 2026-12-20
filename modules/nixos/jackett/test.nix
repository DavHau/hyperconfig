# ./default.nix in a VM (checks.x86_64-linux.jackett): the real Jackett
# (nixpkgs' package and module) with som's shape, its key a random
# value of the jackett-api var's shape (set by hand on som), behind ./front.nix in ../lan-front's
# vhosts (stub oauth2-proxy, ../lan-front/test-stubs.nix). mullvad-egress
# and lan-front are stubbed as options (their own tests cover them); the
# loopback gate is the real table. No internet: no site is searched.
# Covered: preStart writes the var's key, loopback bind and no external
# access into ServerConfig.json and seeds ./indexers.json once (a UI
# change survives a restart); Jackett listens on 127.0.0.1 only, as uid
# jackett; its API answers the var's key and refuses a wrong one
# (Torznab caps/search of the aggregate feed `all` through the LAN
# port); the LAN port serves only the feeds and /dl/ (UI, admin API,
# other spellings and encoded traversal refused) and logs no request
# (key in the query); the public vhost gates everything behind the
# login; a cross-site request (refused at server level) logs nothing either; another uid cannot dial the backend port, nginx can; the unit
# is declared tunneled (tunnel users, dns.services, tunnelOnly listener).
{ pkgs }:
let
  inherit (pkgs) lib;
  port = 9117;
  backendPort = 3348;
  publicPort = 8443;
  host = "jackett.example";
  stubs = import ../lan-front/test-stubs.nix { inherit pkgs; };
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
          dns.services = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
          };
          tunnelOnly = lib.mkOption {
            type = lib.types.attrsOf (lib.types.listOf lib.types.str);
            default = { };
          };
          torrent = lib.mkOption { default = "proton"; };
          tunnels = lib.mkOption {
            type = lib.types.attrsOf (lib.types.attrsOf lib.types.anything);
            default = { };
          };
        };
        hyper.lanFront.sites = lib.mkOption { type = lib.types.anything; };
      };
    };
in
pkgs.testers.runNixOSTest {
  name = "jackett";
  globalTimeout = 900;
  nodes.som =
    { config, ... }:
    let
      site = config.hyper.lanFront.sites.jackett;
      vhosts = import ../lan-front/vhosts.nix { inherit lib; } {
        name = "jackett";
        inherit (site) port locations lanLocations quietLogs;
        hostNames = [
          "som.lan"
          "127.0.0.1"
        ];
        public = stubs.public {
          inherit host;
          port = publicPort;
        };
      };
      gen = config.clan.core.vars.generators.jackett-api;
    in
    {
      imports = [
        stubOptions
        ./default.nix
        ../../../hyperhermes/modules/exposure.nix
      ];
      virtualisation.memorySize = 2048;
      hyper.jackett = {
        enable = true;
        publicHost = host;
      };
      networking.nftables.enable = true;
      networking.firewall.enable = false;
      systemd.services.test-vars = {
        wantedBy = [ "multi-user.target" ];
        before = [ "jackett.service" ];
        requiredBy = [ "jackett.service" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          set -eu
          # set by hand on som (the generator refuses): a key of Jackett's shape
          if [ ! -d /run/test-vars/jackett-api ]; then
            install -d -m 0755 /run/test-vars /run/test-vars/jackett-api
            ${pkgs.openssl}/bin/openssl rand -hex 16 | tr -d '\n' > /run/test-vars/jackett-api/key
            chown ${gen.files.key.owner} /run/test-vars/jackett-api/key
          fi
        '';
      };
      services.hyperhermes.exposure = {
        enable = true;
        fetchMetadataGate.virtualHosts = [
          "jackett"
          "jackett-public"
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
      ];
      environment.etc."jackett-declared.json".text = builtins.toJSON {
        inherit (config.hyper.mullvadEgress) tunnels tunnelOnly;
        dns = config.hyper.mullvadEgress.dns.services;
      };
    };

  testScript = ''
    import json
    som.wait_for_unit("test-vars.service")
    som.wait_for_unit("nginx.service")
    som.wait_for_unit("jackett.service")
    som.wait_for_open_port(${toString backendPort}, timeout=300)

    key = som.succeed("cat /run/test-vars/jackett-api/key").strip()
    assert len(key) == 32, "key length"
    conf = "/var/lib/jackett/.config/Jackett"
    lan = "http://127.0.0.1:${toString port}"
    lh = "-H 'Host: som.lan'"
    pub = "http://127.0.0.1:${toString publicPort}"
    ph = "-H 'Host: ${host}'"
    feed = "/api/v2.0/indexers/all/results/torznab/api"
    def code(args):
        return som.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' --path-as-is {args} || true").strip()

    with subtest("declared on the tunnel"):
        d = json.loads(som.succeed("cat /etc/jackett-declared.json"))
        assert d["tunnels"]["proton"]["users"] == ["jackett"], d
        assert d["tunnelOnly"]["jackett"] == ["127.0.0.1:${toString backendPort}"], d
        assert "jackett" in d["dns"], d

    with subtest("preStart: the var's key, loopback only, indexers seeded"):
        c = json.loads(som.succeed(f"cat {conf}/ServerConfig.json"))
        assert c["APIKey"] == key, "APIKey is not the var's"
        assert c["AllowExternal"] is False and c["LocalBindAddress"] == "127.0.0.1", c.get("LocalBindAddress")
        ids = som.succeed(f"ls {conf}/Indexers").split()
        for i in ["1337x", "eztv", "kickasstorrents-to", "rutracker-ru", "thepiratebay", "therarbg", "torrentgalaxyclone", "yts"]:
            assert f"{i}.json" in ids, ids
        out = som.succeed("ss -Hltnpe 'sport = :${toString backendPort}'")
        assert "127.0.0.1:${toString backendPort}" in out and "uid:276" in out, out
        assert "*:${toString backendPort}" not in out and "[::]:${toString backendPort}" not in out, out
        # IPv4 only (a tunnel with dead IPv6 hung every search): the switch
        # reaches the running process
        pid = som.succeed("systemctl show -p MainPID --value jackett.service").strip()
        som.succeed(f"tr '\\0' '\\n' < /proc/{pid}/environ | grep -qx DOTNET_SYSTEM_NET_DISABLEIPV6=1")

    with subtest("a UI change to the indexers survives a restart; the key does not"):
        som.succeed(f"rm {conf}/Indexers/yts.json")
        som.succeed(f"jq '.APIKey = \"x\"' {conf}/ServerConfig.json > /tmp/c && cp /tmp/c {conf}/ServerConfig.json")
        som.succeed("systemctl restart jackett.service")
        som.wait_for_open_port(${toString backendPort}, timeout=300)
        assert "yts.json" not in som.succeed(f"ls {conf}/Indexers")
        assert json.loads(som.succeed(f"cat {conf}/ServerConfig.json"))["APIKey"] == key

    with subtest("Torznab through the LAN port: the key works, others do not"):
        som.wait_until_succeeds(f"curl -sf {lh} '{lan}{feed}?t=caps&apikey={key}' | grep -q '<caps>'", timeout=180)
        caps = som.succeed(f"curl -sf {lh} '{lan}{feed}?t=caps&apikey={key}'")
        assert 'supportedParams="q,season,ep"' in caps, caps
        bad = som.succeed(f"curl -s {lh} '{lan}{feed}?t=search&q=x&apikey=wrong'")
        assert "Invalid API Key" in bad, bad
        assert code(f"{lh} '{lan}/api/v2.0/indexers/eztv/results/torznab/?t=caps&apikey={key}'") == "200"
        assert code(f"{lh} '{lan}/api/v2.0/indexers/type:public/results/torznab/api?t=caps&apikey={key}'") == "200"

    with subtest("LAN port: no UI, no admin API, no traversal"):
        for p in ["/", "/UI/Dashboard", "/api/v2.0/server/config", "/api/v2.0/indexers",
                  "/api/v2.0/indexers/all/config", "/API/v2.0/server/config",
                  "/api/v2.0/indexers/all/results", "/bh/x/", "/dl/yts/x",
                  "/api/v2.0/indexers/all/results/torznab/api/../../../../server/config",
                  "/api/v2.0/indexers/all/results/torznab/api/%2e%2e/x"]:
            c = code(f"{lh} '{lan}{p}?apikey={key}'")
            assert c in ("400", "403"), (p, c)
        assert code(f"{lh} '{lan}/api/v2.0/indexers/%2e%2e/results/torznab/api?apikey={key}'") in ("400", "403")

    with subtest("login redirect drops the query"):
        loc = som.succeed(f"curl -s -o /dev/null -w '%{{redirect_url}}' {ph} '{pub}{feed}?t=search&apikey={key}'")
        assert "apikey" not in loc and loc.endswith("/torznab/api"), loc
        som.succeed(f"curl -s -o /dev/null {ph} '{pub}/oauth2/start?rd=https://x/y?apikey={key}'")
        som.succeed(f"curl -s -o /dev/null -H 'Host: other.example' '{lan}{feed}?apikey={key}' || true")
        # refused at server level (Fetch Metadata gate), still unlogged
        assert code(f"{lh} -H 'Sec-Fetch-Site: cross-site' -H 'Sec-Fetch-Mode: cors' '{lan}{feed}?apikey={key}'") == "403"
        assert code(f"{ph} -H 'Sec-Fetch-Site: cross-site' -H 'Sec-Fetch-Mode: cors' '{pub}{feed}?apikey={key}'") == "403"

    with subtest("no request logged with the key"):
        som.succeed("systemctl kill -s USR1 nginx.service || true")
        logs = som.succeed("cat /var/log/nginx/*.log 2>/dev/null || true") + som.succeed("journalctl -u nginx --no-pager")
        assert key not in logs, "the key is in nginx's logs"

    with subtest("public vhost: everything behind the login"):
        for p in ["/", f"{feed}?t=caps", "/api/v2.0/server/config"]:
            assert code(f"{ph} '{pub}{p}'") == "307", p
        assert code(f"{ph} -H 'Cookie: _stub_session=ok' '{pub}/api/v2.0/server/config'") != "307"

    with subtest("backend port: nginx and root only"):
        som.fail("runuser -u probe -- curl -sf -m 5 http://127.0.0.1:${toString backendPort}/")
        som.succeed("runuser -u nginx -- curl -s -m 5 -o /dev/null http://127.0.0.1:${toString backendPort}/")
  '';
}
