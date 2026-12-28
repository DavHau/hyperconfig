# checks.x86_64-linux.slot-backup: a container slot's copy on another machine.
#
# som runs a real slot (`web`, its own dataset, a PostgreSQL that is written to
# all the time) and holds a second one as a plain directory (`plain`); nas
# keeps their repos. Without ./default.nix there is no job (evaluated).
#   - both slots reach nas; scratch paths, and what the slot is not, do not;
#   - no snapshot and no mount stays, after success, a failure, a stop and a
#     power cut in the middle; the cut run is resumed and completes;
#   - after the slot's root is emptied, the restored one starts and its
#     PostgreSQL recovers: every row up to the snapshot, none missing;
#   - a slot's key opens its own repo only; nas has no way to read it;
#   - a slot without a root is skipped, without a failed unit;
#   - the metrics hold the time of the snapshot, and stay when a run fails.
# The alert rules go through promtool first.
{ pkgs, hyperhermes }:
let
  inherit (pkgs) lib;
  common = import "${hyperhermes}/checks/slots/common.nix" { inherit pkgs; };
  keys = import "${pkgs.path}/nixos/tests/ssh-keys.nix" pkgs;
  containers = "/var/lib/nixos-containers";

  rules = pkgs.writeText "rules.yml" (
    builtins.toJSON {
      groups = [
        {
          name = "t";
          rules = map (r: {
            alert = r.uid;
            # as Grafana's condition (../monitoring-alerts.nix, `rule`)
            expr = "(${r.expr}) > 0";
            inherit (r) for;
          }) (import ./rules.nix);
        }
      ];
    }
  );
  series = metric: slot: values: {
    series = ''slot_backup_${metric}_timestamp_seconds{instance="h",slot="${slot}"}'';
    inherit values;
  };
  at = eval_time: alertname: slots: {
    inherit eval_time alertname;
    exp_alerts = map (slot: {
      exp_labels = {
        instance = "h";
        inherit slot;
      };
    }) slots;
  };
  cases = pkgs.writeText "cases.yml" (
    builtins.toJSON {
      rule_files = [ "${rules}" ];
      evaluation_interval = "10m";
      tests = [
        {
          interval = "10m";
          input_series = [
            (series "last_success" "stale" "60x700")
            (series "last_finish" "stale" "60x700")
            (series "data_since" "stale" "60x700")
            # a first upload of four days, done at 96 h; the next run at 122 h
            (series "last_success" "slow" "0x575 60x155 432000x500")
            (series "last_finish" "slow" "0x575 345600x155 439200x500")
            (series "data_since" "slow" "60x1300")
            (series "last_success" "new" "0x1300")
            (series "last_finish" "new" "0x1300")
            (series "data_since" "new" "60x1300")
            # a night's run each day
            (series "last_success" "nightly" "60x143 86400x143 172800x143 259200x143 345600x130")
            (series "last_finish" "nightly" "60x143 86400x143 172800x143 259200x143 345600x130")
            (series "data_since" "nightly" "60x700")
          ];
          alert_rule_test = [
            (at "60h" "slot-backup-stale" [ ])
            (at "64h" "slot-backup-stale" [ "stale" ])
            (at "110h" "slot-backup-stale" [ "stale" ])
            (at "190h" "slot-backup-never" [ ])
            (at "194h" "slot-backup-never" [ "new" ])
          ];
        }
      ];
    }
  );
  rulesOk = pkgs.runCommand "slot-backup-rules" { nativeBuildInputs = [ pkgs.prometheus.cli ]; } ''
    promtool test rules ${cases}
    touch $out
  '';

  # The clan, as far as the modules read it.
  clanStub =
    machine:
    { lib, ... }:
    {
      options.clan.core = {
        settings.directory = lib.mkOption { default = ./test-clan; };
        settings.machine.name = lib.mkOption { default = machine; };
        vars.generators = lib.mkOption {
          default = { };
          type = lib.types.attrsOf (
            lib.types.submodule (
              { name, ... }:
              let
                generator = name;
              in
              {
                freeformType = lib.types.anything;
                options.files = lib.mkOption {
                  type = lib.types.attrsOf (
                    lib.types.submodule (
                      { name, ... }:
                      {
                        freeformType = lib.types.anything;
                        options.path = lib.mkOption { default = "/etc/test-vars/${generator}/${name}"; };
                      }
                    )
                  );
                };
              }
            )
          );
        };
      };
    };

  # The slot's own system: rows 1, 2, 3, ..., one transaction each.
  webSystem =
    (pkgs.nixos {
      imports = [ hyperhermes.nixosModules.slot ];
      networking.hostName = "";
      system.stateVersion = lib.trivial.release;
      services.postgresql.enable = true;
      systemd.services.writer = {
        wantedBy = [ "multi-user.target" ];
        after = [ "postgresql.target" ];
        requires = [ "postgresql.target" ];
        path = [ pkgs.postgresql ];
        serviceConfig.User = "postgres";
        script = ''
          psql -Xqc 'create table if not exists t (n int primary key, x text); create table if not exists mark (x text)'
          while true; do
            psql -Xqc "insert into t select coalesce(max(n), 0) + 1, repeat(md5(random()::text), 50) from t"
          done
        '';
      };
    }).toplevel;

  without =
    (pkgs.nixos {
      imports = [
        hyperhermes.nixosModules.container-slots
        ../borgbackup-resume
      ];
      services.container-slots = {
        enable = true;
        uplink = "eth1";
        uplinkMac = "52:54:00:12:01:01";
        lanIPv4 = "192.168.1.0/24";
        ipv6Prefix = "2001:db8:1:2";
        slots.web = {
          id = 4;
          mode = "isolated";
          storage.enable = true;
        };
      };
    }).config.services.borgbackup.jobs;
in
assert without == { };
pkgs.testers.runNixOSTest {
  name = "slot-backup";
  globalTimeout = 1800;

  nodes.nas = {
    imports = [
      (clanStub "nas")
      ./server.nix
      ../borgbackup-resume
    ];
    services.openssh = {
      enable = true;
      hostKeys = lib.mkForce [
        {
          type = "ed25519";
          path = "/etc/ssh/test_host_key";
        }
      ];
    };
    environment.etc."ssh/test_host_key" = {
      source = keys.snakeOilEd25519PrivateKey;
      mode = "0600";
    };
  };

  nodes.som =
    { config, nodes, ... }:
    {
      imports = [
        (clanStub "som")
        common.slotHost
        hyperhermes.nixosModules.container-slots
        ./default.nix
        ../borgbackup-resume
      ];
      virtualisation = {
        memorySize = 2560;
        cores = 2;
        vlans = [ 1 ];
        emptyDiskImages = [
          {
            size = 4096;
            driveConfig.deviceExtraOpts.serial = "tpool";
          }
        ];
      };
      networking = {
        hostId = "8425e349";
        interfaces.eth1.ipv4.addresses = lib.mkForce [ ];
        interfaces.eth1.ipv6.addresses = lib.mkForce [ ];
        hosts.${(lib.head nodes.nas.networking.interfaces.eth1.ipv4.addresses).address} = [ "nas.d" ];
      };
      systemd.network.networks."40-br0".address = [ "192.168.1.200/24" ];
      programs.ssh.knownHosts."nas.d".publicKey = keys.snakeOilEd25519PublicKey;
      environment.etc = {
        "rules-ok".source = rulesOk;
      }
      // lib.mapAttrs' (n: v: lib.nameValuePair "test-vars/slot-backup-${n}" { text = v; mode = "0600"; }) {
        "web/passphrase" = "web-secret";
        "plain/passphrase" = "plain-secret";
        "empty/passphrase" = "empty-secret";
        "web/key" = builtins.readFile keys.snakeOilEd25519PrivateKey;
        "plain/key" = builtins.readFile keys.snakeOilPrivateKey;
        "empty/key" = builtins.readFile keys.snakeOilPrivateKey;
      };

      services.container-slots = {
        enable = true;
        uplink = "eth1";
        uplinkMac = common.uplinkMacOf config;
        lanIPv4 = "192.168.1.0/24";
        ipv6Prefix = "2001:db8:1:2";
        deployKeys = [ common.adminKey ];
        storage = {
          enable = true;
          rootParent = "tpool/slots";
          scratchParent = "tpool/nobackup/slots";
          backup = {
            # slow enough to be cut off
            uploadLimit = 3000;
            startAt = "*-01-01 00:00:00";
          };
        };
        slots.web = {
          id = 4;
          mode = "isolated";
          autoStart = false;
          storage.enable = true;
          initialSystem = webSystem;
        };
        slots.plain = {
          id = 5;
          mode = "isolated";
          autoStart = false;
        };
        slots.empty = {
          id = 6;
          mode = "isolated";
          autoStart = false;
          storage.enable = true;
        };
      };
      hyper.borgbackupResume = {
        bootDelaySec = 20;
        pollSec = 5;
        retryBaseSec = 5;
      };
    };

  testScript = ''
    WEB = "${containers}/web"

    def job(slot):
        return f"borgbackup-job-slot-{slot}.service"

    def sql(query):
        leader = som.succeed("machinectl show web -p Leader --value").strip()
        som.succeed(f"cat > /tmp/q <<'EOF'\n{query}\nEOF")
        return som.succeed(f"nsenter -t {leader} -a /run/current-system/sw/bin/runuser -u postgres -- /run/current-system/sw/bin/psql -XqAt < /tmp/q").strip()

    def clean():
        som.succeed("test -z \"$(zfs list -H -t snapshot -o name | grep slot-backup)\"")
        som.fail("grep -r . /var/lib/slot-backup/*/snapshot")
        som.fail("findmnt -rn | grep /run/slot-backup")

    def metrics():
        som.succeed("systemctl start slot-backup-check.service")
        out = som.succeed("cat /var/lib/slot-backup/metrics/slot-backup.prom")
        return {l.split('"')[1]: int(l.split()[-1]) for l in out.splitlines() if l.startswith("slot_backup_last_success")}

    # no resume from here on: a failed run would come back by itself later
    def forget(slot):
        som.succeed(f"systemctl stop borgbackup-resume-slot-{slot}.timer borgbackup-resume-slot-{slot}.service")
        som.succeed(f"rm -f /var/lib/borgbackup-resume/slot-{slot}")

    def files(slot):
        last = som.succeed(f"borg-job-slot-{slot} list --short --last 1").strip()
        return last, som.succeed(f"borg-job-slot-{slot} list --short ::{last}").splitlines()

    def start_slot():
        som.succeed("systemctl start container@web")
        som.wait_until_succeeds("machinectl show web -p Leader --value", timeout=90)
        leader = som.succeed("machinectl show web -p Leader --value").strip()
        som.wait_until_succeeds(f"nsenter -t {leader} -a /run/current-system/sw/bin/systemctl is-active writer", timeout=120)

    start_all()
    som.wait_for_unit("multi-user.target")
    nas.wait_for_unit("sshd.service")

    with subtest("one job per slot"):
        som.succeed(f"systemctl cat {job('web')} {job('plain')} {job('empty')}")

    with subtest("a pool, a running slot with its own PostgreSQL, a plain one"):
        som.succeed(
            "zpool create -O mountpoint=none -O acltype=posix -O xattr=sa tpool /dev/disk/by-id/virtio-tpool",
            "zfs create -o com.sun:auto-snapshot=false tpool/nobackup",
            "zfs create -o mountpoint=${containers} tpool/containers",
            "chmod 0700 ${containers}",
            "mkdir -p ${containers}/plain/etc ${containers}/plain/var/tmp ${containers}/other",
            "echo mine > ${containers}/plain/etc/f; echo x > ${containers}/plain/var/tmp/junk; echo y > ${containers}/other/f",
        )
        start_slot()
        assert som.succeed(f"findmnt -rn -o SOURCE --mountpoint {WEB}").strip() == "tpool/slots/web"
        som.succeed("echo junk > /var/lib/slot-scratch/web/var-tmp/junk")
        som.succeed(f"head -c 60M /dev/urandom > {WEB}/srv-data; chown 1234:1235 {WEB}/srv-data")
        sql("insert into mark values ('before')")

    with subtest("cut off by a power cut: no snapshot stays, the run is resumed"):
        som.succeed(f"systemctl start --no-block {job('web')}")
        nas.wait_until_succeeds("[ $(du -sm /pool11/enc/clan-backup/slots/som/web/data | cut -f1) -ge 10 ]", timeout=240)
        som.succeed("zfs list -H -t snapshot tpool/slots/web@slot-backup-web")
        som.succeed("sync")
        som.crash()
        som.start()
        som.wait_for_unit("multi-user.target")
        som.succeed("zpool import -f tpool")
        som.wait_until_succeeds("findmnt --mountpoint ${containers}", timeout=30)
        som.wait_until_succeeds("journalctl -b -u borgbackup-resume-slot-web -o cat | grep -q 'interrupted by a reboot'", timeout=180)
        som.wait_until_succeeds(f"[ \"$(systemctl show -P ActiveState {job('web')})\" = inactive ] && test -e /var/lib/slot-backup/web/ok", timeout=300)
        clean()
        start_slot()

    with subtest("both slots reach nas, without scratch and without neighbours"):
        begin = int(som.succeed("date +%s"))
        rows = int(sql("select max(n) from t"))
        som.succeed(f"systemctl start --wait {job('web')} {job('plain')}")
        clean()
        name, web = files("web")
        assert "srv-data" in web and any(f.endswith("/PG_VERSION") for f in web), web[:50]
        assert not [f for f in web if f.startswith(("scratch/", "var/tmp/", "var/cache/", "root/.cache/"))], web
        _, plain = files("plain")
        assert "etc/f" in plain and not [f for f in plain if "junk" in f or "other" in f or "nixos-containers" in f], plain
        m = metrics()
        assert m.keys() == {"web", "plain"} and all(t >= begin for t in m.values()), m
        sql("insert into mark values ('after')")

    with subtest("a slot without a root is skipped"):
        som.succeed(f"systemctl start --wait {job('empty')}")
        som.fail(f"systemctl is-failed {job('empty')}")

    with subtest("a slot's key opens its own repo only; nas can't read"):
        def list_plain(slot):
            return f"BORG_BASE_DIR=/tmp/{slot} BORG_PASSPHRASE=plain-secret BORG_RELOCATED_REPO_ACCESS_IS_OK=yes BORG_RSH='ssh -i /etc/test-vars/slot-backup-{slot}/key -o BatchMode=yes -o ControlPath=none' borg list borg@nas.d:/pool11/enc/clan-backup/slots/som/plain"
        som.succeed(list_plain("plain"))
        assert "not allowed" in som.fail(list_plain("web") + " 2>&1")
        som.fail("ssh -n -i /etc/test-vars/slot-backup-web/key -o BatchMode=yes borg@nas.d id | grep uid")
        nas.fail("BORG_PASSPHRASE= BORG_RELOCATED_REPO_ACCESS_IS_OK=yes borg list /pool11/enc/clan-backup/slots/som/web")
        nas.fail("grep -rl 'web-secret' /etc /var/lib /pool11")
        nas.succeed("grep -- '--storage-quota 100G' /etc/ssh/authorized_keys.d/borg")

    with subtest("a failed run: the unit fails, nothing stays, the time does not move"):
        before = metrics()
        forget("web")
        forget("plain")
        nas.succeed("systemctl stop sshd.service")
        som.fail(f"systemctl start --wait {job('web')}")
        som.succeed(f"systemctl is-failed {job('web')}")
        clean()
        assert metrics() == before
        nas.succeed("systemctl start sshd.service")

    with subtest("a huge sparse file fails its slot at once"):
        som.succeed("truncate -s 5T ${containers}/plain/hole")
        som.fail(f"systemctl start --wait {job('plain')}")
        som.succeed(f"journalctl -u {job('plain')} | grep 'holes included'")
        # more than a shell's integer holds
        som.succeed("rm ${containers}/plain/hole", "truncate -s 5E ${containers}/plain/a ${containers}/plain/b")
        som.fail(f"timeout 60 systemctl start --wait {job('plain')}")
        som.succeed(f"systemctl is-failed {job('plain')}", "rm ${containers}/plain/a ${containers}/plain/b")
        forget("plain")
        clean()

    with subtest("a snapshot is not forgotten while its pool doesn't answer"):
        som.succeed("mkdir -p /var/lib/slot-backup/old && echo nopool/x@slot-backup-old > /var/lib/slot-backup/old/snapshot")
        som.fail("systemctl start slot-backup-check.service")
        som.succeed("test -s /var/lib/slot-backup/old/snapshot && rm -r /var/lib/slot-backup/old")

    with subtest("a stopped run: nothing stays"):
        som.succeed(f"head -c 40M /dev/urandom > {WEB}/more")
        som.succeed(f"systemctl start --no-block {job('web')}")
        som.wait_until_succeeds("zfs list -H -t snapshot tpool/slots/web@slot-backup-web", timeout=60)
        som.succeed(f"systemctl stop {job('web')}")
        clean()

    with subtest("the slot, emptied, starts from the restored copy, PostgreSQL too"):
        som.succeed("systemctl stop container@web")
        som.succeed(
            f"find {WEB} -mindepth 1 -maxdepth 1 -exec rm -rf --one-file-system {{}} +",
            f"zfs create -o mountpoint=/tpool-r tpool/r && chmod 0700 /tpool-r && mkdir /tpool-r/root && cd /tpool-r/root && borg-job-slot-web extract --numeric-ids ::{name}",
            "test $(stat -c %a /tpool-r) = 700",
            f"cp -a /tpool-r/root/. {WEB}/",
        )
        assert som.succeed(f"stat -c '%u %g' {WEB}/srv-data").split() == ["1234", "1235"]
        start_slot()
        assert sql("select x from mark") == "before"
        n, top = sql("select count(*), max(n) from t").split("|")
        assert n == top and int(n) >= rows > 0, (n, top, rows)
        som.succeed(f"cat {WEB}/var/log/journal/*/* | grep -a 'automatic recovery in progress' >/dev/null || journalctl -D {WEB}/var/log/journal | grep 'automatic recovery in progress'")
  '';
}
