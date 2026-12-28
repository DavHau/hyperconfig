# Per-user /tmp (./default.nix) on a ZFS /tmp emptied at boot
# (../zfs-ephemeral-tmp.nix). alice and bob each see only their own temp
# files, over ssh, su and their systemd user manager; a system service
# running as alice with the instance binds (as the hermes agents have)
# shares her view; root sees everything. Leftovers in the shared dirs move
# into their owners' instances at boot, stale systemd-private dirs go, and
# a reboot empties /tmp but not /var/tmp.
#
# /var/tmp's dataset: `machine` runs without it and switches to it, which
# only creates it and leaves what is open alone. `moved` boots with it over a
# filled old /var/tmp (test VMs always boot their base system, so not the
# same machine): everything is moved over, stays private, has no snapshots,
# and a limit stops one user only.
{ pkgs }:
let
  inherit (pkgs) lib;
  # nixpkgs' fixed test key: a generated one in keyFiles is IFD (sshd reads
  # keyFiles at eval time).
  sshKeys = import (pkgs.path + "/nixos/tests/ssh-keys.nix") pkgs;
  user = name: {
    isNormalUser = true;
    openssh.authorizedKeys.keys = [ sshKeys.snakeOilEd25519PublicKey ];
  };
  dataset = "tpool/nobackup/var-tmp";

  machine = { config, ... }: {
    imports = [
      ./default.nix
      ../zfs-ephemeral-tmp.nix
    ];
    virtualisation.emptyDiskImages = [ 4096 ];
    boot.supportedFilesystems = [ "zfs" ];
    networking.hostId = "8425e349";
    boot.zfs.extraPools = [ "tpool" ];
    # Virtio disks have no /dev/disk/by-id entry.
    boot.zfs.devNodes = "/dev";
    # Stands in for the installer: the pool and the empty dataset exist
    # before the first boot imports them.
    systemd.services.make-tpool = {
      requiredBy = [ "zfs-import-tpool.service" ];
      before = [ "zfs-import-tpool.service" ];
      requires = [ "dev-vdb.device" ];
      after = [ "dev-vdb.device" ];
      unitConfig.DefaultDependencies = false;
      serviceConfig.Type = "oneshot";
      path = [ config.boot.zfs.package ];
      script = ''
        zpool import tpool 2>/dev/null && zpool export tpool && exit 0
        zpool create -f tpool /dev/vdb
        zfs create -o mountpoint=legacy tpool/tmp
        zfs snapshot tpool/tmp@blank
        zpool export tpool
      '';
    };
    # The test VM's mounts come from virtualisation.fileSystems.
    virtualisation.fileSystems."/tmp" = {
      device = "tpool/tmp";
      fsType = "zfs";
      # mkVMOverride replaces the module's fileSystems."/tmp".options here.
      options = [
        "nofail"
        "x-systemd.before=local-fs.target"
      ];
    };

    hyper.zfsEphemeralTmp.dataset = "tpool/tmp";
    hyper.perUserTmp.enable = true;
    # / is ext4 in the VM: null by default, as on such a host.
    specialisation.dataset.configuration.hyper.perUserTmp = { inherit dataset; };

    users.users.alice = user "alice";
    users.users.bob = user "bob";
    services.openssh.enable = true;

    systemd.services.agent-alice = {
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        User = "alice";
        BindPaths = [
          "/tmp/.inst/alice:/tmp"
          "/var/tmp/.inst/alice:/var/tmp"
        ];
        ExecStart = "${pkgs.bash}/bin/bash -c 'touch /tmp/from-service && exec sleep infinity'";
      };
    };
  };
in
pkgs.testers.runNixOSTest {
  name = "per-user-tmp";

  nodes = {
    inherit machine;
    moved = {
      imports = [ machine ];
      hyper.perUserTmp = {
        inherit dataset;
        quota = lib.mkDefault "40M";
      };
      # a volume, made later: `zfs userspace` fails on it
      hyper.zfsGrowth.ownerDatasets = [ "tpool/vol" ];
      specialisation.nolimit.configuration.hyper.perUserTmp.quota = null;
    };
  };

  testScript = ''
    machine.start()
    def ssh(user, cmd):
        # -n: ssh would otherwise read the test driver's command stream.
        return f"ssh -n -i /root/key -o StrictHostKeyChecking=no -o BatchMode=yes {user}@localhost '{cmd}'"

    machine.wait_for_unit("multi-user.target")

    with subtest("first boot: /tmp already on the dataset; plant leftovers"):
        machine.succeed("test \"$(findmnt -no SOURCE,FSTYPE /tmp)\" = 'tpool/tmp zfs'")
        machine.succeed(
            "install -o alice -m 600 /dev/null /var/tmp/alice-leftover",
            "install -d -o bob /var/tmp/systemd-private-00000000000000000000000000000000-x.service-abc",
            "install -o root /dev/null /var/tmp/root-file",
            "install -o alice /dev/null /var/tmp/root-file$'\\t'",
        )
        # Outside boot the sweep leaves running sessions' files alone.
        machine.succeed("systemctl restart per-user-tmp-sweep.service")
        machine.succeed("test -e /var/tmp/alice-leftover")
        machine.shutdown()
        machine.start()
        machine.wait_for_unit("multi-user.target")
        machine.wait_for_unit("sshd.service")
        machine.succeed("install -m 600 ${sshKeys.snakeOilEd25519PrivateKey} /root/key")

    with subtest("/tmp is the rolled-back ZFS dataset"):
        machine.succeed("test \"$(findmnt -no SOURCE,FSTYPE /tmp)\" = 'tpool/tmp zfs'")
        machine.succeed("systemctl is-active tmp-rollback.service")

    with subtest("boot sweep moved alice's leftover, dropped the stale private dir"):
        machine.succeed("test -e /var/tmp/.inst/alice/alice-leftover")
        machine.fail("test -e /var/tmp/alice-leftover")
        machine.fail("ls -d /var/tmp/systemd-private-0000*")
        machine.succeed("test -e /var/tmp/root-file && test -e /var/tmp/.inst/alice/root-file$'\\t'")

    with subtest("each user sees only their own temp files"):
        machine.succeed(ssh("alice", "touch /tmp/a-ssh /var/tmp/a-ssh"))
        machine.succeed(ssh("bob", "touch /tmp/b-ssh"))
        machine.succeed(ssh("alice", "test -e /tmp/a-ssh && test ! -e /tmp/b-ssh"))
        machine.succeed(ssh("bob", "test ! -e /tmp/a-ssh && test ! -e /var/tmp/a-ssh"))
        machine.succeed(ssh("bob", "test -z \"$(ls -A /tmp)\" || ! ls -A /tmp | grep -q a-"))
        machine.fail(ssh("bob", "ls /tmp/.inst/alice"))
        machine.succeed(ssh("alice", "test -e /var/tmp/alice-leftover"))

    with subtest("su and the user manager get the same private view"):
        machine.succeed("su - alice -c 'test -e /tmp/a-ssh'")
        machine.succeed("su - bob -c 'test ! -e /tmp/a-ssh'")
        machine.succeed("loginctl enable-linger alice")
        machine.wait_for_unit("user@1000.service")
        machine.succeed("systemd-run -M alice@ --user --wait --pipe ${pkgs.runtimeShell} -c 'touch /tmp/a-user && test -e /tmp/a-ssh'")

    with subtest("a service with the instance binds shares the user's view"):
        machine.wait_for_unit("agent-alice.service")
        machine.succeed(ssh("alice", "test -e /tmp/from-service"))
        machine.succeed(ssh("bob", "test ! -e /tmp/from-service"))

    with subtest("root sees everything; nothing leaks into the host namespace"):
        machine.succeed("test -e /tmp/.inst/alice/a-ssh -a -e /tmp/.inst/alice/a-user -a -e /tmp/.inst/bob/b-ssh")
        machine.succeed("test \"$(stat -c %a /tmp/.inst)\" = 0")
        machine.fail("test -e /tmp/a-ssh")
        machine.succeed("test \"$(findmnt -n /tmp | wc -l)\" = 1")

    with subtest("reboot empties /tmp, keeps /var/tmp"):
        machine.shutdown()
        machine.start()
        machine.wait_for_unit("multi-user.target")
        machine.fail("test -e /tmp/.inst/alice/a-ssh")
        machine.succeed("test -d /tmp/.inst/alice")
        machine.succeed("test -e /var/tmp/.inst/alice/a-ssh")

    # Each instance has its own tmpfiles line, which shields it from the
    # parent's aging unless the line carries an age itself.
    with subtest("instances age: /tmp after a day, /var/tmp after 15"):
        machine.succeed(ssh("alice", "touch /tmp/stale /var/tmp/stale"))
        machine.succeed("date -s @$(( $(date +%s) + 2 * 86400 ))")
        machine.succeed("systemd-tmpfiles --clean")
        machine.fail("test -e /tmp/.inst/alice/stale")
        machine.succeed("test -e /var/tmp/.inst/alice/stale")
        machine.succeed("date -s @$(( $(date +%s) + 14 * 86400 ))")
        machine.succeed("systemd-tmpfiles --clean")
        machine.fail("test -e /var/tmp/.inst/alice/stale")

    dataset = "${dataset}"
    source = "findmnt -n -o SOURCE --mountpoint /var/tmp"

    with subtest("without a dataset (ext4) /var/tmp stays on /"):
        machine.fail(source)
        machine.fail("systemctl cat per-user-tmp-storage.service")

    with subtest("a switch creates the dataset and touches nothing in use"):
        machine.succeed(ssh("alice", "echo data > /var/tmp/in-use"))
        pid = machine.succeed("systemctl show -P MainPID agent-alice.service").strip()
        machine.succeed("/run/current-system/specialisation/dataset/bin/switch-to-configuration test >&2")
        assert machine.succeed("systemctl show -P MainPID agent-alice.service").strip() == pid
        machine.succeed(f"zfs list {dataset}")
        machine.fail(source)
        machine.succeed(ssh("alice", "test -e /var/tmp/in-use"))
        machine.succeed(f"nsenter -t {pid} -m test -e /var/tmp/in-use")
        machine.succeed("systemctl show -P Result per-user-tmp-move-in.service | grep -qx success")
        # created, but not mounted before the next boot: the metrics leave it out
        machine.succeed("systemctl start zfs-growth-metrics.service")
        machine.shutdown()

    move_in = "per-user-tmp-move-in.service"

    with subtest("a boot with an old /var/tmp under the dataset moves everything over"):
        moved.start()
        moved.wait_for_unit("multi-user.target")
        assert moved.succeed(source).strip() == dataset
        # mounted and still empty
        moved.succeed("systemctl start zfs-growth-metrics.service")
        moved.succeed(
            "mkdir /under && mount --bind /var /under",
            "install -d -m 0000 /under/tmp/.inst && install -d -m 1777 /under/tmp/.inst/{alice,bob,gone}",
            "install -d -o alice /under/tmp/.inst/alice/tree/sub && echo data > /under/tmp/.inst/alice/tree/sub/f",
            "ln -s /etc/shadow /under/tmp/.inst/alice/link",
            "chown -R -h alice /under/tmp/.inst/alice/tree /under/tmp/.inst/alice/link",
            "echo bob > /under/tmp/.inst/bob/secret && chown bob /under/tmp/.inst/bob/secret && chmod 600 /under/tmp/.inst/bob/secret",
            "echo gone > /under/tmp/.inst/gone/f",
            "install -o alice -m 600 /dev/null /under/tmp/alice-late",
            "echo root > /under/tmp/root-data",
            # names that split wrongly: a tab alone, and root's name plus one
            "echo tab > /under/tmp/$'\\t' && echo tail > /under/tmp/root-data$'\\t' && chown alice /under/tmp/*$'\\t'",
        )
        moved.shutdown()
        moved.start()
        moved.wait_for_unit("multi-user.target")
        moved.wait_for_unit("sshd.service")
        moved.succeed("install -m 600 ${sshKeys.snakeOilEd25519PrivateKey} /root/key")
        assert moved.succeed(source).strip() == dataset
        moved.wait_until_succeeds(f"systemctl show -P ActiveState {move_in} | grep -qx inactive", timeout=60)
        print(moved.succeed(f"journalctl -b -o cat -u per-user-tmp-storage -u {move_in}"))
        assert moved.succeed(ssh("alice", "cat /var/tmp/tree/sub/f")).strip() == "data"
        assert moved.succeed(ssh("alice", "readlink /var/tmp/link")).strip() == "/etc/shadow"
        moved.succeed(ssh("alice", "test -O /var/tmp/tree/sub/f && test -O /var/tmp/alice-late"))
        assert moved.succeed(ssh("bob", "cat /var/tmp/secret")).strip() == "bob"
        moved.succeed("test \"$(stat -c %a /var/tmp/.inst/bob/secret)\" = 600")
        assert moved.succeed("cat /var/tmp/root-data").strip() == "root"
        assert moved.succeed("cat /var/tmp/.inst/alice/$'\\t' /var/tmp/.inst/alice/root-data$'\\t'").split() == ["tab", "tail"]
        moved.fail("test -e /var/tmp/.inst/alice/root-data")
        assert moved.succeed("cat /var/tmp/.inst/gone/f").strip() == "gone"
        moved.succeed("mount --bind /var /under")
        assert moved.succeed("find /under/tmp ! -type d").strip() == ""

    with subtest("still private: users, the service, modes, no suid"):
        moved.succeed("test \"$(stat -c '%a %U' /var/tmp /var/tmp/.inst | paste -sd,)\" = '1777 root,0 root'")
        moved.fail("test -e /var/tmp/.inst/.incoming")
        moved.succeed(ssh("bob", "test ! -e /var/tmp/tree && test ! -L /var/tmp/link"))
        moved.fail(ssh("bob", "ls /var/tmp/.inst/alice"))
        moved.succeed(ssh("alice", "touch /var/tmp/new"))
        pid = moved.succeed("systemctl show -P MainPID agent-alice.service").strip()
        moved.succeed(f"nsenter -t {pid} -m test -e /var/tmp/new")
        moved.succeed("findmnt -n -o OPTIONS --mountpoint /var/tmp | grep nosuid | grep -q nodev")

    with subtest("a later switch leaves the mount and the services alone; the limit can go"):
        moved.succeed(f"zfs get -Hp -o value userquota@alice {dataset} | grep -qx {40 * 2**20}")
        moved.succeed("/run/current-system/specialisation/nolimit/bin/switch-to-configuration test >&2")
        assert moved.succeed(source).strip() == dataset
        assert moved.succeed("systemctl show -P MainPID agent-alice.service").strip() == pid
        moved.succeed(ssh("alice", "test -e /var/tmp/new"))
        moved.succeed(f"zfs get -Hp -o value userquota@alice {dataset} | grep -qxE '0|none'")
        moved.succeed(f"zfs set userquota@alice=40M {dataset}")

    with subtest("instances of other accounts are emptied, but stay"):
        moved.succeed("touch -d '20 days ago' /var/tmp/.inst/gone/f")
        # ctime counts as well: look from 20 days on
        moved.succeed("date -s @$(( $(date +%s) + 20 * 86400 )) && systemd-tmpfiles --clean")
        moved.succeed("test -d /var/tmp/.inst/gone && test ! -e /var/tmp/.inst/gone/f")
        moved.succeed(ssh("alice", "touch /var/tmp/new"))

    with subtest("a name that is taken: both are kept; too much for the pool: stays, the unit fails"):
        moved.succeed(
            "echo old > /under/tmp/.inst/alice/new",
            "l=$(printf 'n%.0s' $(seq 255)); touch /under/tmp/.inst/alice/$l /var/tmp/.inst/alice/$l",
            # the size check must not trip over a line break in the name
            "head -c 30M /dev/urandom > /under/tmp/.inst/bob/$'big\\n2'",
            "head -c 30M /dev/urandom > /under/tmp/.inst/bob/big",
            "zfs create -o canmount=off tpool/fill",
            "zfs set refreservation=$(( $(zfs get -Hp -o value available tpool) - 50 * 1024 * 1024 )) tpool/fill",
        )
        moved.succeed(f"systemctl start {move_in}")
        moved.wait_until_succeeds(f"systemctl show -P ActiveState {move_in} | grep -qx failed", timeout=60)
        moved.succeed("test ! -s /var/tmp/.inst/alice/new")
        assert moved.succeed("cat /var/tmp/.inst/alice/new.old-1").strip() == "old"
        moved.succeed("test $(ls /var/tmp/.inst/alice | grep -c '^n\\{240,\\}') = 2")
        moved.succeed("test -s /under/tmp/.inst/bob/big && test ! -e /var/tmp/.inst/bob/big")
        moved.succeed("test -s /under/tmp/.inst/bob/$'big\\n2' && test ! -e /var/tmp/.inst/bob/$'big\\n2'")
        moved.succeed(f"journalctl -o cat -u {move_in} | grep -q '^2 entries are still'")
        moved.succeed(f"journalctl -o cat -u {move_in} | grep -q 'too much for the pool in this run'")
        moved.succeed("zfs destroy tpool/fill && rm /under/tmp/.inst/bob/big*")

    with subtest("no snapshots; the limit stops one user only"):
        assert moved.succeed(f"zfs get -H -o value com.sun:auto-snapshot {dataset}").strip() == "false"
        # ZFS notices a limit that is passed some seconds late
        moved.fail(ssh("alice", "for i in $(seq 60); do head -c 2M /dev/urandom > /var/tmp/f$i || exit 1; sync; sleep 0.5; done"))
        moved.succeed(ssh("bob", "head -c 2M /dev/urandom > /var/tmp/f"))

    with subtest("the metric names who holds what there"):
        moved.succeed(f"zfs set userquota@bob=none {dataset}")
        moved.succeed(ssh("bob", "head -c 1100M /dev/urandom > /var/tmp/much"), "zpool sync tpool")
        moved.succeed("systemctl start zfs-growth-metrics.service")
        bob = f"grep -q 'dataset=\"{dataset}\",owner=\"bob\"' /run/zfs-growth/owners.prom"
        moved.succeed(bob)
        # one that can't be read: the others are still written, the unit fails
        # (a run of the timer's under way would be joined, not started anew)
        moved.succeed("systemctl stop zfs-growth-metrics.timer zfs-growth-metrics.service")
        moved.succeed("rm /run/zfs-growth/owners.prom && zfs create -s -V 16M tpool/vol && udevadm settle")
        moved.fail("systemctl start zfs-growth-metrics.service")
        moved.succeed(bob)
        moved.wait_until_succeeds("zfs destroy tpool/vol", timeout=30)
        moved.succeed("systemctl start zfs-growth-metrics.service")
  '';
}
