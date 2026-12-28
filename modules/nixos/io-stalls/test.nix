# checks.x86_64-linux.io-stalls: the disk under the probe's ZFS pool stops
# answering while one service writes a lot to another disk. The record must
# say how long, name that service and what the blocked task waited for;
# ordinary load must leave no record. Then ./rule.nix through promtool, with
# the stalls of som's evening of 2026-12-28 against a host that only has
# short ones.
{ pkgs }:
let
  inherit (pkgs) lib;
  r = import ./rule.nix;
  # Seconds stalled so far, every 5 min from 22:20 to 23:20 on som: 68 s at
  # 22:27, 18 s at 23:06, 66 s at 23:17 (TeamClaude's lag).
  som = [ 0 0 68 68 68 68 68 68 68 68 86 86 152 ];
  rules = pkgs.writeText "rules.yml" (
    builtins.toJSON {
      groups = [
        {
          name = "t";
          rules = [
            {
              alert = "stalled";
              inherit (r) expr;
            }
          ];
        }
      ];
    }
  );
  cases = pkgs.writeText "cases.yml" (
    builtins.toJSON {
      rule_files = [ "${rules}" ];
      evaluation_interval = "1m";
      tests = [
        {
          interval = "5m";
          input_series = [
            {
              series = ''io_stall_seconds_total{instance="som"}'';
              values = lib.concatMapStringsSep " " toString som;
            }
            {
              series = ''io_stall_last_seconds{instance="som",writer="nix-daemon.service",reader="user-1005"}'';
              values = "66x12";
            }
            # eight waits of 6 s spread over the hour: no alert
            {
              series = ''io_stall_seconds_total{instance="quiet"}'';
              values = "0 0 6 6 12 18 18 24 30 36 36 42 48";
            }
            # restarted after its stalls: no names, still an alert
            {
              series = ''io_stall_seconds_total{instance="restarted"}'';
              values = "0 0 90 90 90 0 0 0 0 0 0 0 0";
            }
            # hangs for the first time, nothing recorded yet
            {
              series = ''io_stall_running_seconds{instance="hung"}'';
              values = "0x11 90";
            }
          ];
          promql_expr_test = [
            {
              expr = "count by (instance, writer, reader) (${r.expr})";
              eval_time = "60m";
              exp_samples = [
                {
                  labels = ''{instance="som", writer="nix-daemon.service", reader="user-1005"}'';
                  value = 1;
                }
                {
                  labels = ''{instance="hung"}'';
                  value = 1;
                }
                {
                  labels = ''{instance="restarted"}'';
                  value = 1;
                }
              ];
            }
          ];
        }
        # Two series for some minutes, the older one, of a longer wait, without
        # an end marker: the newer one is named.
        {
          interval = "1m";
          input_series = [
            {
              series = ''io_stall_seconds_total{instance="two"}'';
              values = "0x9 90x6 100x4";
            }
            {
              series = ''io_stall_last_seconds{instance="two",writer="a",reader="b"}'';
              values = "_x9 90x6";
            }
            {
              series = ''io_stall_last_seconds{instance="two",writer="c",reader="b"}'';
              values = "_x16 10x4";
            }
          ];
          promql_expr_test = [
            {
              expr = "count by (instance, writer, reader) (${r.expr})";
              eval_time = "19m";
              exp_samples = [
                {
                  labels = ''{instance="two", writer="c", reader="b"}'';
                  value = 1;
                }
              ];
            }
          ];
        }
      ];
    }
  );
in
pkgs.testers.runNixOSTest {
  name = "io-stalls";

  nodes.machine = {
    imports = [ ./default.nix ];
    networking.hostId = "9a3c51e8";
    boot.supportedFilesystems = [ "zfs" ];
    environment.systemPackages = [
      pkgs.lvm2
      pkgs.prometheus.cli
      pkgs.python3
    ];
    virtualisation = {
      memorySize = 1536;
      emptyDiskImages = [ 512 ];
    };
    # The test puts the probe on its own pool first.
    systemd.services.io-stalls.wantedBy = lib.mkForce [ ];
    # A process name that is not UTF-8 must not end the recorder.
    systemd.services.odd-name = {
      wantedBy = [ "multi-user.target" ];
      serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 -c 'import time; open(\"/proc/self/comm\", \"wb\").write(bytes([255, 254])); time.sleep(1e6)'";
    };
    systemd.services.hog.script = ''
      while true; do
        dd if=/dev/zero of=/hog bs=1M count=20 oflag=direct conv=notrunc 2>/dev/null
        sleep 0.2
      done
    '';
  };

  testScript = ''
    import json

    machine.succeed("python3 -P ${./test_io_stalls.py} ${./io_stalls.py}")

    PROM = "/run/io-stalls/io-stalls.prom"

    def records():
        out = machine.succeed("journalctl -u io-stalls -o cat --no-pager")
        return [json.loads(x) for x in out.splitlines() if x.startswith("{")]

    def ended():
        return [r for r in records() if r["event"] == "fsync hung"]

    machine.wait_for_unit("multi-user.target")
    machine.succeed(
        "dmsetup create slow --table \"0 $(blockdev --getsz /dev/vdb) linear /dev/vdb 0\"",
        "zpool create -m /var/lib/io-stalls tank /dev/mapper/slow",
        "systemctl start hog io-stalls",
        "systemctl is-active odd-name",
    )

    with subtest("load alone leaves no record"):
        machine.wait_until_succeeds(f"grep -E '^io_stall_probes_total ([3-9]|[1-9][0-9])' {PROM}", timeout=90)
        assert records() == [], records()
        machine.succeed(f"promtool check metrics < {PROM} || [ $? = 3 ]")  # 3 = style

    with subtest("a hung fsync is recorded with its suspects"):
        machine.succeed("dmsetup suspend --noflush --nolockfs slow")
        # It shows while it still hangs.
        machine.wait_until_succeeds(f"grep -E '^io_stall_running_seconds ([6-9]|[1-9][0-9])' {PROM}", timeout=60)
        # Named before it ends.
        hanging = [r for r in records() if r["event"] == "fsync hangs"]
        assert len(hanging) == 1 and next(iter(hanging[0]["writers_mb_s"])) == "hog.service", hanging
        assert ended() == [], records()
        machine.succeed("dmsetup resume slow")
        machine.wait_until_succeeds("journalctl -u io-stalls -o cat | grep -q '\"fsync hung\"'", timeout=60)
        found = ended()
        print(found)
        assert len(found) == 1, found
        r = found[0]
        assert r["seconds"] >= 5, r
        assert next(iter(r["writers_mb_s"])) == "hog.service", r
        assert any("zil_commit" in x for x in r["blocked"]), r
        assert "io_full" in r["pressure"] and r["disks"], r
        machine.wait_until_succeeds(f"grep -E '^io_stalls_total 1$' {PROM}", timeout=30)
        assert machine.succeed("systemctl show -P NRestarts io-stalls").strip() == "0"
        machine.succeed(f"grep -E '^io_stall_last_seconds.writer=\"hog.service\"' {PROM}")
        machine.succeed(f"promtool check metrics < {PROM} || [ $? = 3 ]")

    with subtest("the alert"):
        machine.succeed("promtool test rules ${cases}")
  '';
}
