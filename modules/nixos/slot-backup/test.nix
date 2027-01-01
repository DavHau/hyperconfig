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
#   - two big first uploads give their turns to a small slot that waits, in the
#     same run, and go on from what they sent; turns go in the order asked for;
#   - the infra agent's state (../infra-space/backup.nix, a tree): a database
#     written to all the time and the notes arrive, private files, keys and
#     caches don't; lost, its job fails and deletes nothing; restored as
#     described there, the database is whole;
#   - the metrics hold the time of the snapshot, and stay when a run fails.
# The alert rules go through promtool first.
{ pkgs, hyperhermes }:
let
  inherit (pkgs) lib;
  common = import "${hyperhermes}/checks/slots/common.nix" { inherit pkgs; };
  keys = import "${pkgs.path}/nixos/tests/ssh-keys.nix" pkgs;
  containers = "/var/lib/nixos-containers";
  agentHome = "${containers}/infra-space/var/lib/hermes/infra/home";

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
            # backed up on the first day; since then its runs only wait
            (series "last_success" "waiting" "3600x1300")
            (series "last_finish" "waiting" "3600x1300")
            (series "data_since" "waiting" "60x1300")
          ]
          ++ map (s: series "working_since" s "0x1300") [
            "stale"
            "new"
            "nightly"
            "waiting"
          ]
          ++ [
            (series "working_since" "slow" "60x1300")
            # cut and started again all the time
            (series "last_success" "cut" "0x1300")
            (series "last_finish" "cut" "0x1300")
            (series "data_since" "cut" "60x1300")
            (series "working_since" "cut" (lib.concatStringsSep " " (lib.genList (_: "60x4 0x4") 130)))
          ];
          alert_rule_test = [
            (at "35h" "slot-backup-stale" [ ])
            (at "35h" "slot-backup-slow" [ ])
            (at "39h" "slot-backup-stale" [
              "stale"
              "new"
              "waiting"
            ])
            (at "39h" "slot-backup-slow" [
              "stale"
              "slow"
              "new"
              "waiting"
              "cut"
            ])
            (at "110h" "slot-backup-stale" [
              "stale"
              "new"
              "waiting"
            ])
            (at "110h" "slot-backup-slow" [
              "stale"
              "new"
              "waiting"
              "cut"
            ])
            (at "190h" "slot-backup-never" [ ])
            (at "195h" "slot-backup-never" [
              "new"
              "waiting"
              "cut"
            ])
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
    virtualisation.diskSize = 6144;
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
        ../infra-space/backup.nix
        ../borgbackup-resume
      ];
      environment.systemPackages = [ pkgs.sqlite ];
      # the agent: a database whose rows stay in the -wal. Its home is bound in,
      # as a container does it: the way there on the host is root's.
      systemd.services.agent = {
        serviceConfig = {
          User = "infra";
          BindPaths = "${agentHome}:/agent";
        };
        script = ''
          exec ${pkgs.python3}/bin/python3 -P ${pkgs.writeText "agent.py" ''
            import sqlite3, time
            db = sqlite3.connect("/agent/state.db", isolation_level=None)
            db.execute("pragma journal_mode=wal")
            db.execute("pragma wal_autocheckpoint=0")
            db.execute("create table if not exists messages (n integer primary key, x text)")
            while True:
                db.execute("insert into messages (x) values (hex(randomblob(500)))")
                time.sleep(0.01)
          ''}
        '';
      };
      users.users.infra = {
        uid = 1203;
        isSystemUser = true;
        group = "users";
      };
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
      //
        lib.mapAttrs'
          (
            n: v:
            lib.nameValuePair "test-vars/slot-backup-${n}" {
              text = v;
              mode = "0600";
            }
          )
          {
            "web/passphrase" = "web-secret";
            "plain/passphrase" = "plain-secret";
            "empty/passphrase" = "empty-secret";
            "big/passphrase" = "big-secret";
            "infra-space/passphrase" = "infra-secret";
            "infra-space/key" = common.sshKeys.bob.priv;
            "big/key" = common.sshKeys.alice.priv;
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
            turnTime = 15;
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
        slots.big = {
          id = 7;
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
        # not there yet: counted, with no backup
        assert m.pop("infra-space") == 0
        assert m.keys() == {"web", "plain"} and all(t >= begin for t in m.values()), m
        sql("insert into mark values ('after')")

    with subtest("two big uploads don't keep a small slot waiting"):
        def show(slot, prop):
            return som.succeed(f"systemctl show -P {prop} {job(slot)}").strip()
        som.succeed(
            "mkdir -p ${containers}/big/etc",
            "head -c 500M /dev/urandom > ${containers}/big/data",
            f"mkdir {WEB}/data2 && head -c 500M /dev/urandom | split -b 1M -a 3 - {WEB}/data2/f",
        )
        som.succeed(f"systemctl start --no-block {job('web')} {job('big')}")
        for slot in ["web", "big"]:
            som.wait_until_succeeds(f"test -s /var/lib/slot-backup/{slot}/at", timeout=60)
        runs = {s: show(s, "InvocationID") for s in ["web", "big"]}
        before = metrics()["plain"]
        som.succeed(f"systemctl start --no-block {job('plain')}")
        # waits: not at work, and the metric says so
        som.succeed("systemctl start slot-backup-check.service")
        som.succeed("grep -x 'slot_backup_working_since_timestamp_seconds{slot=\"plain\"} 0' /var/lib/slot-backup/metrics/slot-backup.prom")
        som.succeed("grep 'working_since_timestamp_seconds{slot=\"big\"} [1-9]' /var/lib/slot-backup/metrics/slot-backup.prom")
        som.wait_until_succeeds(f"[ $(cat /var/lib/slot-backup/plain/ok) -gt {before} ]", timeout=120)
        for slot, run in runs.items():
            assert (show(slot, "ActiveState"), show(slot, "InvocationID")) == ("active", run), slot
        som.succeed(f"journalctl -u {job('web')} -u {job('big')} | grep 'gives its turn'")
        for slot, run in runs.items():
            som.wait_until_succeeds(f"[ $(systemctl show -P ActiveState {job(slot)}) = inactive ]", timeout=600)
            assert (show(slot, "Result"), show(slot, "InvocationID")) == ("success", run), slot
        # the last part went on from the checkpoint: what it sent is not all
        sent = som.succeed(f"journalctl -u {job('big')} -o cat | grep '^This archive:' | tail -1").split()
        assert sent[-1] == "MB" and 0 < float(sent[-2]) < 515, sent
        assert "data" in files("big")[1]
        clean()
        som.succeed(f"rm -r {WEB}/data2")

    with subtest("turns go in the order they were asked for"):
        for i in [1, 2]:
            som.succeed(f"systemd-run --unit=hold{i} flock /run/slot-backup/turn.{i} $(command -v sleep) infinity")
            som.wait_until_fails(f"flock -n /run/slot-backup/turn.{i} true", timeout=20)
        order = ["plain", "big", "web"]
        for slot in order:
            som.succeed(f"systemctl start --no-block {job(slot)}")
            som.wait_until_succeeds(f"systemd-cgls -l --no-pager -u {job(slot)} | grep -q 'flock 7\\|sleep 5'", timeout=30)
        # one stopped while it waits: cut off, neither failed nor done
        som.succeed(f"systemctl stop {job('web')}")
        som.fail(f"systemctl is-failed {job('web')}")
        som.succeed("test -e /var/lib/borgbackup-resume/slot-web")
        som.succeed(f"systemctl start --no-block {job('web')}")
        som.wait_until_succeeds(f"systemd-cgls -l --no-pager -u {job('web')} | grep -q 'flock 7'", timeout=30)
        som.succeed("systemctl stop hold1")
        for slot in order:
            som.wait_until_succeeds(f"[ $(systemctl show -P ActiveState {job(slot)}) = inactive ]", timeout=120)
        som.succeed("systemctl stop hold2")
        taken = metrics()
        assert taken["plain"] < taken["big"] < taken["web"], taken

    with subtest("the look before a run leaves no process behind"):
        look = som.succeed(f"systemctl show -P ExecCondition {job('plain')} | grep -o '/nix/store/[^ ;]*/bin/slot-backup' | head -1").strip()
        som.succeed(f"for i in $(seq 150); do systemd-run -q --wait -u look -p ExecCondition='{look} has-data plain tpool/slots/plain' true || exit 1; done")
        som.fail("journalctl -b | grep 'Found left-over process'")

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

    with subtest("the infra agent's state: lost and restored"):
        HOME = "/var/lib/infra-space/home"
        AGENT = "${agentHome}"
        unit = job("infra-space")
        forget("infra-space")
        # never there, or lost: a failed job, not a skipped one
        som.fail(f"systemctl start --wait {unit}")
        som.succeed(f"systemctl is-failed {unit}")
        # both on one dataset, the home bound to itself as ../spaces/host.nix does
        som.succeed(
            "zfs create -o mountpoint=/var/lib/infra-space tpool/infra",
            f"mkdir -p {HOME} /var/lib/infra-space/a/home $(dirname {AGENT})",
            f"mount --bind /var/lib/infra-space/a $(dirname {AGENT})",
            f"mount --bind {HOME} {HOME}",
        )
        kept = {
            f"{AGENT}/memories/m.md": "memory",
            f"{AGENT}/skills/s/SKILL.md": "skill",
            f"{AGENT}/cache/scratch/job-notes.md": "goes on here",
            f"{HOME}/decisions/inbox.jsonl": "decision",
            f"{HOME}/.local/share/promises/open/p": "promise",
            f"{HOME}/hermes/workspace/sleep/notes.md": "note",
            f"{HOME}/hyperconfig/.jj/repo/op": "commits",
            f"{HOME}/hermes/workspace/pebble/PebbleOS/.git/objects/o": "commits",
            f"{HOME}/.x-test/clone/.git/objects/o": "commits",
        }
        left = [
            f"{AGENT}/.env",
            f"{AGENT}/cache/scratch/build/big",
            f"{AGENT}/logs/l",
            f"{HOME}/.cache/c",
            f"{HOME}/hermes/workspace/sleep/priv/night",
            f"{HOME}/hermes/workspace/pebble/private/night",
            f"{HOME}/hermes/workspace/pebble/fw-a/build-test/o",
            f"{HOME}/hyperconfig-topic/f",
            f"{HOME}/projects/p/node_modules/m",
            f"{HOME}/.x-test/clone/src",
        ]
        for path, text in [*kept.items(), *((p, "no") for p in left)]:
            som.succeed(f"mkdir -p $(dirname {path}) && echo '{text}' > {path}")
        som.succeed(f"chown -R 1203:100 {AGENT} {HOME} && chmod 0700 {AGENT} {HOME}")
        som.succeed("systemctl start agent")
        count = f"sqlite3 'file:{AGENT}/state.db?mode=ro' 'select count(*) from messages'"
        som.wait_until_succeeds(f"[ $({count}) -gt 200 ]", timeout=60)

        rows = int(som.succeed(count))
        som.succeed(f"systemctl start --wait {unit}")
        clean()
        som.succeed("systemctl is-active agent")
        archive, listed = files("infra-space")
        top = {AGENT: "agent", HOME: "home"}
        def inside(path):
            root = AGENT if path.startswith(AGENT) else HOME
            return top[root] + path[len(root):]
        for path in [*kept, f"{AGENT}/state.db", f"{AGENT}/state.db-wal"]:
            assert inside(path) in listed, (path, listed)
        for path in left:
            assert inside(path) not in listed, path
        assert not [f for f in listed if "/priv" in f or f.endswith(("-shm", "/.env"))], listed
        assert metrics()["infra-space"] > 0

        # another file system below it would be missing from the snapshot
        som.succeed(f"mkdir {HOME}/m && mount -t tmpfs none {HOME}/m")
        som.fail(f"systemctl start --wait {unit}")
        som.succeed(f"journalctl -u {unit} | grep 'is mounted below it'", f"umount {HOME}/m")

        # single files, written by the agent's user
        som.succeed(
            "install -d -o infra /tmp/restored",
            f"borg-job-slot-infra-space export-tar ::{archive} - agent/skills home/decisions"
            " | runuser -u infra -- tar -C /tmp/restored -x",
            "grep decision /tmp/restored/home/decisions/inbox.jsonl && grep skill /tmp/restored/agent/skills/s/SKILL.md",
        )

        # lost
        som.succeed("systemctl stop agent")
        som.succeed(f"rm -rf {AGENT}; find {HOME} -mindepth 1 -delete")
        ok = metrics()["infra-space"]
        som.fail(f"systemctl start --wait {unit}")
        # there, but empty
        som.succeed(f"mkdir {AGENT}")
        som.fail(f"systemctl start --wait {unit}")
        som.succeed(f"journalctl -u {unit} | grep '{AGENT} is empty'")
        clean()
        assert files("infra-space")[0] == archive
        assert metrics()["infra-space"] == ok

        # the steps of ../infra-space/backup.nix
        som.succeed(
            "mkdir -m 0700 /var/lib/restore && mkdir /var/lib/restore/x && cd /var/lib/restore/x"
            f" && borg-job-slot-infra-space extract --numeric-ids ::{archive}",
            "test $(stat -c %a /var/lib/restore) = 700",
            f"rmdir {AGENT} && mv -T /var/lib/restore/x/agent {AGENT}",
            "cd /var/lib/infra-space && umount home && mv home home.old && mv -T /var/lib/restore/x/home home",
            f"mount --bind {HOME} {HOME}",
        )
        for path, text in kept.items():
            assert som.succeed(f"cat {path}").strip() == text, path
        for path in [AGENT, HOME, f"{AGENT}/state.db"]:
            assert som.succeed(f"stat -c '%u %g' {path}").split() == ["1203", "100"], path
        assert som.succeed(f"stat -c %a {AGENT} {HOME}").split() == ["700", "700"]
        # every row up to the snapshot, most of them only in the -wal
        # (looked at in a copy: root would leave files of its own beside it)
        som.succeed(f"mkdir /tmp/look && cp {AGENT}/state.db {AGENT}/state.db-wal /tmp/look/")
        saved = int(som.succeed("sqlite3 /tmp/look/state.db 'select count(*) from messages'"))
        assert saved >= rows, (saved, rows)
        # and the agent goes on with it
        som.succeed("systemctl start agent")
        som.wait_until_succeeds(f"[ $({count}) -gt {saved} ]", timeout=60)
        som.succeed("systemctl stop agent")
        assert som.succeed(f"sqlite3 {AGENT}/state.db 'pragma integrity_check'").strip() == "ok"
        n, last = som.succeed(f"sqlite3 {AGENT}/state.db 'select count(*), max(n) from messages'").strip().split("|")
        assert n == last, (n, last)
        som.succeed(f"systemctl start --wait {unit}")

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
