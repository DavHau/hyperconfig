# checks.x86_64-linux.bitmagnet-rematch: torrents named as in the real index
# (the 1982 series Pumuckl, the film of 2025) get their work, season and
# episode, from the crawler's queue as well as from ./rematch.nix's pass over
# what is already indexed. som's package and ./rematch.nix with a real postgres
# and a stub of TMDB.
#   - before: the default workflow without the strict rules matches none;
#   - the pass doesn't start by itself; killed in the middle and after a reboot
#     of the machine it goes on where it was, and it ends by itself;
#   - it touches no row it doesn't match; unclear ones and those with a banned
#     name stay unmatched;
#   - it waits while the disk is busy and doesn't wait for fsyncs;
#   - `undo` takes back its matches and only those.
# ./rematch-rule.nix goes through promtool.
{ pkgs }:
let
  inherit (pkgs) lib;
  package = import ./package.nix { inherit pkgs; };
  rule = import ./rematch-rule.nix;
  rules = pkgs.writeText "rules.yml" (
    builtins.toJSON {
      groups = [
        {
          name = "t";
          rules = [
            {
              alert = rule.uid;
              inherit (rule) expr for;
            }
          ];
        }
      ];
    }
  );
  series = name: instance: values: {
    series = ''bitmagnet_rematch_${name}{instance="${instance}"}'';
    inherit values;
  };
  cases = pkgs.writeText "cases.yml" (
    builtins.toJSON {
      rule_files = [ "${rules}" ];
      evaluation_interval = "5m";
      tests = [
        {
          interval = "5m";
          input_series = [
            (series "last_progress_timestamp_seconds" "stuck" "0x360")
            (series "active" "stuck" "1x360")
            (series "last_progress_timestamp_seconds" "going" "0+300x360")
            (series "active" "going" "1x360")
            (series "last_progress_timestamp_seconds" "done" "0x360")
            (series "active" "done" "0x360")
          ];
          alert_rule_test = [
            {
              eval_time = "11h";
              alertname = rule.uid;
              exp_alerts = [ ];
            }
            {
              eval_time = "13h";
              alertname = rule.uid;
              exp_alerts = [ { exp_labels.instance = "stuck"; } ];
            }
          ];
        }
      ];
    }
  );
  rulesOk = pkgs.runCommand "bitmagnet-rematch-rule" { nativeBuildInputs = [ pkgs.prometheus.cli ]; } ''
    promtool test rules ${cases}
    touch $out
  '';
in
pkgs.testers.runNixOSTest {
  name = "bitmagnet-rematch";
  globalTimeout = 1200;
  nodes.som =
    { config, ... }:
    {
      imports = [ ./rematch.nix ];
      # What ./default.nix declares; it needs the rest of som.
      options.hyper.bitmagnet.enable = lib.mkEnableOption "";
      config = {
        hyper.bitmagnet.enable = true;
        virtualisation.memorySize = 2048;
        services.postgresql = {
          enable = true;
          package = pkgs.postgresql_17;
          ensureDatabases = [ "bitmagnet" ];
          ensureUsers = [
            {
              name = "bitmagnet";
              ensureDBOwnership = true;
            }
          ];
        };
        services.bitmagnet = {
          enable = true;
          inherit package;
          useLocalPostgresDB = false;
          settings = {
            postgres = {
              host = "/run/postgresql";
              user = "bitmagnet";
              name = "bitmagnet";
            };
            # A harmless placeholder.
            banlist.terms_file = "${pkgs.writeText "terms" "wallaby\n"}";
            tmdb.base_url = "http://127.0.0.1:8099";
          };
        };
        users.users.bitmagnet.uid = 1225;
        systemd.services.bitmagnet = {
          environment.TMDB_API_KEY = "test";
          serviceConfig = {
            DynamicUser = lib.mkForce false;
            # No crawler: there is no network.
            ExecStart = lib.mkForce "${lib.getExe' package "bitmagnet"} worker run --keys=http_server,queue_server";
          };
        };
        systemd.services.bitmagnet-rematch.environment.TMDB_API_KEY = "test";
        systemd.services.bitmagnet-db = {
          wantedBy = [ "multi-user.target" ];
          requires = [ "postgresql.target" ];
          after = [ "postgresql.target" ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = "${pkgs.coreutils}/bin/true";
          };
        };
        systemd.services.tmdb = {
          wantedBy = [ "multi-user.target" ];
          before = [ "bitmagnet.service" ];
          serviceConfig.ExecStart = "${lib.getExe pkgs.python3} -P ${./rematch-test-tmdb.py}";
        };
        # Whether a commit waited for an fsync.
        services.postgresql.settings.log_statement = "none";
        system.extraDependencies = [ rulesOk ];
        environment.systemPackages = [ config.services.postgresql.package ];
      };
    };
  testScript = ''
    import json

    def sql(q):
        return som.succeed(f"runuser -u postgres -- psql -d bitmagnet -v ON_ERROR_STOP=1 -qAt -F '|' <<'Q'\n{q}\nQ").strip()

    def lit(text):
        return "$n$" + text + "$n$"

    n = 0
    def torrent(name, files, size=1_500_000_000, day=1):
        """A torrent as the crawler stores it, unmatched."""
        global n
        n += 1
        h = f"{n:040x}"
        status = "multi" if files else "single"
        at = f"2026-12-{day:02d} 10:00:00+00"
        q = f"insert into torrents(info_hash,name,size,private,created_at,updated_at,files_status,files_count) values ('\\x{h}',{lit(name)},{size},false,'{at}','{at}','{status}',{len(files) or 'null'});"
        for i, (path, mb) in enumerate(files):
            q += f"insert into torrent_files(info_hash,index,path,size,created_at,updated_at) values ('\\x{h}',{i},{lit(path)},{mb}*1000000::bigint,'{at}','{at}');"
        q += f"insert into torrents_torrent_sources(source,info_hash,seeders,leechers,created_at,updated_at) values ('dht','\\x{h}',3,1,'{at}','{at}');"
        q += f"insert into torrent_contents(info_hash,created_at,updated_at,published_at,size,files_count) values ('\\x{h}','{at}','{at}','{at}',{size},{len(files) or 'null'});"
        sql(q)
        return h

    def match(h):
        return sql(f"select content_type,content_source,content_id,episodes::text from torrent_contents where info_hash='\\x{h}'")

    def tags():
        return int(sql("select count(*) from torrent_tags where name='strict-match'"))

    def status():
        return json.loads(som.succeed("bitmagnet-rematch status"))

    som.wait_for_unit("bitmagnet.service")
    som.wait_until_succeeds("runuser -u postgres -- psql -d bitmagnet -c 'select 1 from torrent_contents'", timeout=60)
    som.wait_for_unit("tmdb.service")

    want = {}
    for season, last in ((1, 26), (2, 26)):
        for e in range(1, last + 1):
            long = e % 2
            name = f"meister.-eder.und.sein.-pumuckl.-s-{season:02d}-e-{e:02d}" + (".-german.-ac-3.1080p.-blu-ray.x-265-fu-n" if long else "")
            file = f"Meister.Eder.und.sein.Pumuckl.S{season:02d}E{e:02d}" + (".German.AC3.1080p.BluRay.x265-FuN" if long else "")
            h = torrent(name, [(file + ".mkv", 300), (file + ".mp4", 140), (f"{name}_meta.xml", 0)], day=season * 10 + e // 10)
            want[h] = f'tv_show|tmdb|30688|{{"{season}": {{"{e}": {{}}}}}}'
    film = torrent("www.UIndex.org    -    Pumuckl And The Big Misunderstanding (2025) 1080p BluRay 5.1-WORLD",
                   [("Pumuckl.And.The.Big.Misunderstanding.2025.1080p.BluRay.x264.mp4", 2000)], day=5)
    want[film] = "movie|tmdb|1290937|"
    unclear = [
        torrent("pumuckl", [("Pumuckl.mkv", 900)]),
        torrent("Pumuckl And The Big Misunderstanding (1999) 1080p BluRay.mkv", []),
        torrent("Meister Eder und sein Pumuckl S01E01", [("01 Ein Lied.mp3", 90)]),
        torrent("Meister Eder und sein Pumuckl S01E01 720p", [("Meister.Eder.und.sein.Pumuckl.S01E02.mkv", 300)]),
        torrent("Meister Eder und sein Pumuckl S07E01 720p.mkv", []),
        # A banned name, otherwise as clear as can be; the pass leaves it to the purge.
        torrent("Meister Eder und sein Pumuckl S01E07 720p", [("Meister.Eder.und.sein.Pumuckl.S01E07.wallaby.mkv", 300)]),
    ]
    sql("insert into torrents_torrent_sources(source,info_hash,created_at,updated_at) select 'dht',info_hash,created_at,updated_at from torrents on conflict do nothing")
    untouched = "select md5(string_agg(c::text, ',' order by id)) from torrent_contents c where info_hash in (" + ",".join(f"'\\x{h}'" for h in unclear) + ")"
    before = sql(untouched)

    with subtest("nothing starts by itself"):
        assert som.execute("systemctl is-active bitmagnet-rematch.service")[1].strip() == "inactive"
        assert tags() == 0

    with subtest("it waits while the disk is busy"):
        som.succeed("mkdir -p /run/systemd/system/bitmagnet-rematch.service.d; echo 'some avg10=90.00 avg60=1 avg300=1 total=1' > /run/busy; chmod 644 /run/busy")
        som.succeed("printf '[Service]\\nExecStart=\\nExecStart=${lib.getExe' package "bitmagnet"} rematch run --batch 4 --pause 1s --pressureFile /run/busy --metrics /run/bitmagnet-rematch/bitmagnet-rematch.prom\\n' > /run/systemd/system/bitmagnet-rematch.service.d/t.conf; systemctl daemon-reload")
        som.succeed("bitmagnet-rematch start")
        som.wait_until_succeeds("grep -q 'bitmagnet_rematch_waited_seconds_total [1-9]' /run/bitmagnet-rematch/bitmagnet-rematch.prom", timeout=60)
        assert tags() == 0
        # the real file is readable in the unit's sandbox
        som.succeed("nsenter -t $(systemctl show -P MainPID bitmagnet-rematch) -m -- cat /proc/pressure/io")
        som.succeed("echo 'some avg10=0.00 avg60=1 avg300=1 total=1' > /run/busy")

    with subtest("killed in the middle it goes on, newest first"):
        som.wait_until_succeeds("test $(runuser -u postgres -- psql -d bitmagnet -qAt -c \"select count(*) from torrent_tags\") -ge 8", timeout=120)
        som.succeed("systemctl kill -s KILL bitmagnet-rematch.service")
        part = tags()
        assert part < len(want), part
        assert int(sql("select count(*) from torrent_tags g join torrents t using (info_hash) where t.created_at < '2026-12-20'")) == 0, "newest first"
        reached = status()["Scanned"]
        som.wait_for_unit("bitmagnet-rematch.service", timeout=120)
        som.wait_until_succeeds(f"test $(runuser -u postgres -- psql -d bitmagnet -qAt -c \"select count(*) from torrent_tags\") -gt {part}", timeout=120)
        assert status()["Scanned"] > reached

    with subtest("a reboot of the machine too, and it ends by itself"):
        som.shutdown()
        som.start()
        som.succeed("rm -rf /run/systemd/system/bitmagnet-rematch.service.d; systemctl daemon-reload")
        # The marker file starts it again; "through" is what the database says, not that the unit isn't running (yet).
        som.wait_until_succeeds("bitmagnet-rematch status | grep -v '\"DoneAt\":\"0001' | grep '\"DoneAt\"'", timeout=400)
        som.wait_until_succeeds("test $(systemctl is-active bitmagnet-rematch) = inactive", timeout=60)
        assert som.succeed("systemctl show -P Result bitmagnet-rematch").strip() == "success"
        s = status()
        assert not s["DoneAt"].startswith("0001"), s
        assert s["Scanned"] == len(want) + len(unclear), s

    with subtest("every torrent has its work, season and episode, the unclear ones none"):
        wrong = {h: (match(h), w) for h, w in want.items() if match(h) != w}
        assert not wrong, wrong
        assert sql(untouched) == before, "a row without a match was written"
        assert tags() == len(want)

    with subtest("its commits don't wait for an fsync"):
        assert "synchronous_commit=off" in som.succeed("systemctl show -P Environment bitmagnet-rematch")

    with subtest("new torrents get it from the crawler's queue"):
        h = torrent("meister.-eder.und.sein.-pumuckl.-s-01-e-03", [("Meister.Eder.und.sein.Pumuckl.S01E03.mp4", 300)], day=30)
        job = json.dumps({"ClassifyMode": 0, "ClassifierWorkflow": "", "ClassifierFlags": None, "InfoHashes": [h]})
        sql(f"insert into queue_jobs(fingerprint,queue,payload,run_after,archival_duration,created_at) values ('t','process_torrent',{lit(job)},now(),'24:00:00',now())")
        som.wait_until_succeeds(f"runuser -u postgres -- psql -d bitmagnet -qAt -c \"select content_id from torrent_contents where info_hash='\\\\x{h}'\" | grep -x 30688", timeout=90)
        assert match(h) == 'tv_show|tmdb|30688|{"1": {"3": {}}}', match(h)

    with subtest("undo takes back one work, then all"):
        som.succeed("bitmagnet-rematch undo --content movie:tmdb:1290937")
        assert "1290937" not in match(film), match(film)
        assert tags() == len(want), tags()  # the film's is gone, the new torrent's came
        som.succeed("bitmagnet-rematch undo")
        assert tags() == 0
        assert sql("select count(*) from torrent_contents where content_id is not null") == "0"
        assert sql("select count(*) from torrents") == str(n)
  '';
}
