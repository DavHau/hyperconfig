# checks.x86_64-linux.nix-build-scratch: a sandboxed build that fsyncs 300
# times adds nothing to the pool's log, while the same build with the dataset
# at sync=standard (the control: how it was before) adds every one. The
# dataset is made and mounted by the module, never over running builds, comes
# back after a reboot, and builds go on without it.
{ pkgs }:
pkgs.testers.runNixOSTest {
  name = "nix-build-scratch";

  nodes.machine =
    { config, ... }:
    {
      imports = [
        ./default.nix
        ../nix-daemon-reaper
      ];
      networking.hostId = "9a3c51e8";
      boot.supportedFilesystems = [ "zfs" ];
      boot.zfs.extraPools = [ "tpool" ];
      # Virtio disks have no /dev/disk/by-id entry.
      boot.zfs.devNodes = "/dev";
      virtualisation = {
        memorySize = 2048;
        writableStore = true;
        emptyDiskImages = [ 1024 ];
        additionalPaths = [ pkgs.python3 ];
      };
      nix.settings = {
        sandbox = true;
        substituters = pkgs.lib.mkForce [ ];
      };
      hyper.nixBuildScratch.dataset = "tpool/nobackup/nix-builds";
      systemd.timers.nix-build-dirs-clean.enable = false;
      # The installer's part: the pool exists before the first import.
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
          zpool create -f -O mountpoint=none tpool /dev/vdb
          zfs create -o canmount=off tpool/nobackup
          zpool export tpool
        '';
      };
      environment.etc."sync.nix".text = ''
        { n }: derivation {
          name = "sync-''${n}";
          system = "x86_64-linux";
          builder = "''${builtins.storePath "${pkgs.python3}"}/bin/python3";
          args = [ "-c" "import os; f = os.open('x', os.O_CREAT | os.O_WRONLY); [(os.write(f, b'x' * 4096), os.fsync(f)) for _ in range(300)]; open(os.environ['out'], 'w').write('done')" ];
        }
      '';
    };

  testScript = ''
    DIR = "/nix/var/nix/builds-scratch"
    DATASET = "tpool/nobackup/nix-builds"

    def commits():
        return int(machine.succeed("cat /proc/spl/kstat/zfs/tpool/objset-* | awk '$1 == \"zil_commit_count\" {n += $3} END {print n + 0}'"))

    def build(n):
        before = commits()
        machine.succeed(f"nix-build --no-out-link --argstr n {n} /etc/sync.nix 2>&1")
        return commits() - before

    machine.wait_for_unit("multi-user.target")
    assert machine.succeed(f"findmnt -n -o SOURCE --mountpoint {DIR}").strip() == DATASET

    with subtest("a build's fsyncs stay off the pool's log"):
        n = build("a")
        assert n < 10, n

    with subtest("control: with sync=standard each one is there"):
        machine.succeed(f"zfs set sync=standard {DATASET}")
        n = build("b")
        assert n >= 300, n
        machine.succeed("systemctl restart nix-build-scratch")
        assert machine.succeed(f"zfs get -H -o value sync {DATASET}").strip() == "disabled"

    with subtest("directories of killed workers go here too"):
        machine.succeed(f"mkdir -m 0700 {DIR}/nix-4194000-1 /nix/var/nix/builds/nix-4194000-2")
        machine.succeed("systemctl start nix-build-dirs-clean")
        machine.fail(f"test -e {DIR}/nix-4194000-1")
        machine.fail("test -e /nix/var/nix/builds/nix-4194000-2")

    with subtest("after a reboot"):
        machine.shutdown()
        machine.start()
        machine.wait_for_unit("multi-user.target")
        assert machine.succeed(f"findmnt -n -o SOURCE --mountpoint {DIR}").strip() == DATASET
        assert build("c") < 10

    with subtest("not mounted: builds go on, and nothing is mounted over them"):
        machine.succeed(f"umount {DIR}")
        # no counter here: without a mounted dataset the pool has none
        machine.succeed("nix-build --no-out-link --argstr n d /etc/sync.nix 2>&1")
        machine.succeed(f"mkdir -m 0700 {DIR}/nix-1-1")
        machine.fail("systemctl restart nix-build-scratch")
        machine.fail(f"findmnt --mountpoint {DIR}")
        # the hourly cleaner takes a dead build's directory and tries again
        machine.succeed(f"mv {DIR}/nix-1-1 {DIR}/nix-4194000-1", "systemctl start nix-build-dirs-clean")
        machine.wait_until_succeeds(f"findmnt --mountpoint {DIR}", timeout=30)
  '';
}
