# checks.x86_64-linux.bitmagnet-banlist: ./banlist.nix with som's bitmagnet on
# a real postgres, with harmless placeholder words as banned keywords.
#   - the crawler's and processor's side: the Go tests in ./package.nix; here
#     that bitmagnet takes the private file, and doesn't start without it;
#   - count: the metric, readable for Alloy, counts hits by name and by file;
#   - purge: stopped in the middle and started again by the resume unit, it
#     removes all of them with files and search entries,
#     leaves the rest, blocks the hashes and restarts bitmagnet; then the
#     metric is 0;
#   - no name, hash or keyword in any log.
# The alert rules go through promtool first.
{ pkgs }:
let
  rules = pkgs.writeText "rules.yml" (
    builtins.toJSON {
      groups = [
        {
          name = "t";
          rules = map (r: {
            alert = r.uid;
            inherit (r) expr for;
          }) (import ./banlist-rules.nix);
        }
      ];
    }
  );
  at = eval_time: alertname: fires: {
    inherit eval_time alertname;
    exp_alerts = if fires then [ { exp_labels.instance = "h"; } ] else [ ];
  };
  cases = pkgs.writeText "cases.yml" (
    builtins.toJSON {
      rule_files = [ "${rules}" ];
      evaluation_interval = "10m";
      tests = [
        {
          interval = "10m";
          input_series = [
            {
              series = ''bitmagnet_banned_torrents{instance="h"}'';
              values = "0x5 2x5 0x400";
            }
            {
              series = ''bitmagnet_banned_check_timestamp_seconds{instance="h"}'';
              values = "0x410";
            }
          ];
          alert_rule_test = [
            (at "40m" "bitmagnet-banned-torrents" false)
            (at "70m" "bitmagnet-banned-torrents" true)
            (at "3h" "bitmagnet-banned-torrents" false)
            (at "49h" "bitmagnet-banned-check-stale" false)
            (at "56h" "bitmagnet-banned-check-stale" true)
          ];
        }
      ];
    }
  );
  # 20000 torrents with two files each; banned: every 100th by its name, every
  # 100th + 1 by a file.
  seed = pkgs.writeText "seed.sql" ''
    INSERT INTO torrents (info_hash, name, size, private, created_at, updated_at, files_status, files_count)
      SELECT decode('b' || lpad(to_hex(i), 39, '0'), 'hex'),
        CASE WHEN i % 100 = 0 THEN 'wallaby2019 ' || i ELSE 'garden ' || i END, 5000, false, now(), now(), 'multi', 2
      FROM generate_series(1, 20000) i;
    INSERT INTO torrent_files (info_hash, index, path, size, created_at, updated_at)
      SELECT decode('b' || lpad(to_hex(i), 39, '0'), 'hex'), n,
        CASE WHEN i % 100 = 1 AND n = 1 THEN 'album/wallaby_' || i || '.jpg' ELSE 'album/tree' || n || '.jpg' END, 2500, now(), now()
      FROM generate_series(1, 20000) i, generate_series(0, 1) n;
    INSERT INTO torrent_contents (info_hash, created_at, updated_at, tsv)
      SELECT info_hash, now(), now(), to_tsvector('simple', name) FROM torrents;
    CHECKPOINT;
  '';
in
pkgs.testers.runNixOSTest {
  name = "bitmagnet-banlist";
  globalTimeout = 900;
  nodes.som = {
    imports = [ ./banlist.nix ];
    virtualisation.memorySize = 2048;
    services.postgresql.package = pkgs.postgresql_17;
    services.bitmagnet = {
      enable = true;
      package = import ./package.nix { inherit pkgs; };
      settings = {
        postgres.host = "/run/postgresql";
        postgres.user = "bitmagnet";
        tmdb.enabled = false;
      };
    };
    hyper.bitmagnetBanlist = {
      termsFile = "/etc/terms";
      # a purge that lasts long enough to be killed
      maxMiBPerSecond = 1;
      maxPerMille = 50;
      restartAfterPurge = [ "holds-answers.service" ];
    };
    environment.etc.terms.text = "wallaby*\n";
    systemd.services.bitmagnet.serviceConfig.DynamicUser = pkgs.lib.mkForce false;
    systemd.services.holds-answers = {
      wantedBy = [ "multi-user.target" ];
      script = "exec sleep infinity";
    };
    environment.systemPackages = [ pkgs.prometheus.cli ];
  };
  testScript = ''
    som.wait_for_unit("bitmagnet.service")
    som.wait_for_open_port(3333)

    def sql(q):
        return som.succeed(f"runuser -u postgres -- psql -d bitmagnet -tAc \"{q}\"").strip()

    def metric():
        out = som.succeed("runuser -u nobody -- cat /var/lib/bitmagnet-banlist/banlist.prom")
        return int(next(l.split()[1] for l in out.splitlines() if l.startswith("bitmagnet_banned_torrents ")))

    def pid(unit):
        return som.succeed(f"systemctl show -p MainPID --value {unit}").strip()

    with subtest("alert rules"):
        som.succeed("promtool test rules ${cases}")

    with subtest("count"):
        som.succeed("runuser -u postgres -- psql -d bitmagnet -v ON_ERROR_STOP=1 -qf ${seed}")
        som.succeed("systemctl start bitmagnet-banlist-count.service")
        assert metric() == 400, metric()
        som.succeed("promtool check metrics < /var/lib/bitmagnet-banlist/banlist.prom || [ $? = 3 ]")  # 3 = style

    with subtest("purge: stopped in the middle, resumed"):
        before = pid("bitmagnet.service"), pid("holds-answers.service")
        som.succeed("systemctl start --no-block bitmagnet-banlist-purge.service")
        som.wait_until_succeeds("[ \"$(runuser -u postgres -- psql -d bitmagnet -tAc 'SELECT count(*) FROM torrents')\" -lt 20000 ]", timeout=60)
        som.succeed("systemctl kill -s TERM bitmagnet-banlist-purge.service; systemctl stop bitmagnet-banlist-purge.service")
        left = int(sql("SELECT count(*) FROM torrents"))
        assert 19600 < left < 20000, left
        som.succeed("[ -e /var/lib/bitmagnet-banlist/purge.under-way ]")
        som.succeed("systemctl start bitmagnet-banlist-purge-resume.service")
        som.wait_until_succeeds("[ ! -e /var/lib/bitmagnet-banlist/purge.under-way ]", timeout=300)
        assert sql("SELECT count(*) FROM torrents") == "19600"
        assert sql("SELECT count(*) FROM torrents WHERE name ILIKE '%wallaby%'") == "0"
        assert sql("SELECT count(*) FROM torrent_files WHERE path ILIKE '%wallaby%'") == "0"
        assert sql("SELECT count(*) FROM torrent_contents") == "19600"
        assert sql("SELECT length(bytes) > 0 FROM bloom_filters WHERE key = 'blocked_torrents'") == "t"
        som.wait_until_succeeds("! systemctl is-active bitmagnet-banlist-count.service && grep -qx 'bitmagnet_banned_torrents 0' /var/lib/bitmagnet-banlist/banlist.prom", timeout=120)
        som.wait_for_unit("bitmagnet.service")
        som.wait_for_unit("holds-answers.service")
        after = pid("bitmagnet.service"), pid("holds-answers.service")
        assert before[0] != after[0] and before[1] != after[1], (before, after)

    with subtest("the search finds none"):
        assert sql("SELECT count(*) FROM torrent_contents WHERE tsv @@ 'wallaby2019'::tsquery") == "0"
        assert sql("SELECT count(*) FROM torrent_contents WHERE tsv @@ 'garden'::tsquery") == "19600"

    with subtest("nothing of them in the logs"):
        logged = som.succeed("journalctl -o cat --no-pager -u 'bitmagnet*' -u postgresql").lower()
        assert "removed and blocked: " in logged and "banned torrents in the index: 400" in logged, logged[-3000:]
        assert "wallaby" not in logged and "b0000000000000000000" not in logged

    with subtest("without the private file bitmagnet doesn't start"):
        som.succeed("mv /etc/terms /etc/terms.away; systemctl restart bitmagnet.service || true")
        som.wait_until_succeeds("journalctl -u bitmagnet.service -o cat | grep -F 'banned terms (banlist.terms_file) cannot be opened'", timeout=60)
        som.fail("curl -sf http://127.0.0.1:3333/status")
  '';
}
