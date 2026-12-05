# Entity storage (./default.nix) on a ZFS pool on an empty disk. carol, a
# fresh account, gets her datasets at boot; alice's existing home (cache,
# a big directory, hardlinks, a sparse file, a socket, an xattr, a file
# of another uid) is refused until entity-storage-migrate moves it, with
# her agent service, socket-activated forwarder, user manager and linger
# stopped meanwhile and restored after. Then: layout, snapshot property,
# limits, symlinks to scratch, idempotence, reboot, finalize, a quota
# change on switch and a newly listed user whose home is not shadowed.
{ pkgs }:
let
  inherit (pkgs) lib;
  # Runs as carol in ~/.local (the race subtest).
  racer = pkgs.writers.writePython3 "racer" { } ''
    import ctypes
    import os
    import threading

    libc = ctypes.CDLL(None, use_errno=True)
    RENAME_EXCHANGE = 2


    def state():
        n = 0
        while True:
            try:
                os.symlink("/etc", "state")
            except FileExistsError:
                if os.path.islink("state"):
                    os.unlink("state")
                else:
                    n += 1
                    os.rename("state", f"state.d{n}")


    def share():
        os.symlink("/etc", "share.swap")
        while True:
            libc.renameat2(-100, b"share", -100, b"share.swap", RENAME_EXCHANGE)


    threading.Thread(target=state, daemon=True).start()
    share()
  '';
in
pkgs.testers.runNixOSTest {
  name = "entity-storage";

  nodes.machine =
    { config, ... }:
    {
      imports = [ ./default.nix ];
      virtualisation.emptyDiskImages = [ 1024 ];
      boot.supportedFilesystems = [ "zfs" ];
      networking.hostId = "8425e349";
      boot.zfs.extraPools = [ "tpool" ];
      # Virtio disks have no /dev/disk/by-id entry.
      boot.zfs.devNodes = "/dev";
      # Stands in for the installer: som's pool shape (a snapshotted root,
      # a nobackup dataset with snapshots off) before the first boot.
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
          zpool create -f -O mountpoint=none -O acltype=posixacl -O xattr=sa tpool /dev/vdb
          zfs create -o com.sun:auto-snapshot=true tpool/root
          zfs create -o com.sun:auto-snapshot=false tpool/root/nobackup
          zpool export tpool
        '';
      };

      # alice's home as it was before entity storage, planted once.
      systemd.services.seed-alice = {
        wantedBy = [ "multi-user.target" ];
        before = [ "entity-storage.service" ];
        after = [ "local-fs.target" ];
        unitConfig.DefaultDependencies = false;
        unitConfig.ConditionPathExists = "!/var/lib/seeded";
        serviceConfig.Type = "oneshot";
        path = [
          pkgs.coreutils
          pkgs.attr
        ];
        script = ''
          h=/home/alice
          mkdir -p $h/.cache/pip $h/big $h/work/proj $h/work/data $h/scratch \
            $h/.local/share/containers/storage $h/.local/state/sbox
          head -c 2M /dev/urandom > $h/.cache/pip/blob
          head -c 40M /dev/urandom > $h/big/blob
          head -c 10M /dev/urandom > $h/work/data/blob
          head -c 1M /dev/urandom > $h/.local/share/containers/storage/layer
          echo state > $h/.local/state/sbox/s
          echo notes > $h/scratch/notes
          echo hello > $h/work/proj/file
          ln $h/work/proj/file $h/work/proj/hardlink
          truncate -s 1G $h/work/sparse
          setfattr -n user.tag -v kept $h/work/proj/file
          ${pkgs.python3Minimal}/bin/python3 -c 'import socket; socket.socket(socket.AF_UNIX).bind("/home/alice/work/sock")'
          chown -R alice:users $h
          echo foreign > $h/work/foreign
          chown 4242:4242 $h/work/foreign
          touch /var/lib/seeded
        '';
      };

      users.users.alice = {
        isNormalUser = true;
        linger = true;
      };
      users.users.carol.isNormalUser = true;
      users.users.dan.isNormalUser = true;
      environment.systemPackages = [ pkgs.attr ];

      # Like hermes-agent-<user>: a system service as the user, in her home.
      systemd.services.agent-alice = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          User = "alice";
          WorkingDirectory = "/home/alice";
          ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
        };
      };
      # Like hyperhermes' forwarders: Accept=yes instances as the user.
      systemd.sockets.alice-echo = {
        wantedBy = [ "sockets.target" ];
        listenStreams = [ "127.0.0.1:7777" ];
        socketConfig.Accept = true;
      };
      systemd.services."alice-echo@" = {
        serviceConfig = {
          User = "alice";
          ExecStart = "${pkgs.coreutils}/bin/cat";
          StandardInput = "socket";
        };
      };

      hyper.entityStorage = {
        enable = true;
        dataset = "tpool/root";
        defaults.homeQuota = "32M";
        defaults.scratchQuota = "256M";
        users.alice = { };
        users.carol.scratchQuota = "64M";
      };

      specialisation.changed.configuration = {
        hyper.entityStorage.users.alice.homeQuota = "48M";
        hyper.entityStorage.users.dan = { };
        # A new account, listed in the same switch, whose home tmpfiles and
        # an agent-like service write into at once (like hyperhermes'
        # ~/hermes rules and hermes-agent-<user>): the datasets must come
        # first. Nothing orders the service after entity-storage, so this
        # covers the switch's own ordering.
        users.users.erin.isNormalUser = true;
        hyper.entityStorage.users.erin = { };
        systemd.tmpfiles.rules = [
          "d /home/erin/hermes 0755 erin users -"
          "d /home/erin/hermes/workspace 0755 erin users -"
        ];
        systemd.services.agent-erin = {
          wantedBy = [ "multi-user.target" ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            User = "erin";
            ExecStart = "${pkgs.coreutils}/bin/touch /home/erin/hermes/state";
          };
        };
      };
      # dan has lived here before he is listed.
      systemd.tmpfiles.rules = [ "f /home/dan/keep 0600 dan users - mine" ];
    };

  testScript = ''
    def last_run():
        inv = machine.succeed("systemctl show -p InvocationID --value entity-storage.service").strip()
        return machine.succeed(f"journalctl -o cat _SYSTEMD_INVOCATION_ID={inv}")

    def source(path):
        return machine.succeed(f"findmnt -n -o SOURCE --mountpoint {path}").strip()

    def prop(p, ds):
        return machine.succeed(f"zfs get -H -p -o value {p} {ds}").strip()

    files = "big/blob work/data/blob .cache/pip/blob work/proj/file .local/share/containers/storage/layer"
    sums = "cd /home/alice && sha256sum " + files

    machine.wait_for_unit("multi-user.target")

    with subtest("boot: carol gets her datasets, alice's home is refused, not shadowed"):
        machine.succeed("systemctl is-failed entity-storage.service")
        log = last_run()
        assert "alice: REFUSED: /home/alice is not empty" in log, log
        assert "carol: created tpool/root/home/carol" in log, log
        assert source("/home/carol") == "tpool/root/home/carol"
        assert source("/home/carol/scratch") == "tpool/root/nobackup/scratch/carol"
        assert source("/home/carol/.cache") == "tpool/root/nobackup/scratch/carol/cache"
        assert prop("quota", "tpool/root/nobackup/scratch/carol") == str(64 * 2**20)
        machine.succeed("test \"$(stat -c '%U %a' /home/carol/.local)\" = 'carol 700'")
        machine.fail("zfs list tpool/root/home/alice")
        machine.succeed("test -s /home/alice/big/blob")
        before = machine.succeed(sums)
        machine.wait_for_unit("agent-alice.service")
        machine.wait_for_unit("user@1000.service")

    with subtest("migration refuses foreign mounts and a home over its quota"):
        machine.succeed("mkdir /home/alice/mnt && mount -t tmpfs none /home/alice/mnt")
        out = machine.fail("entity-storage-migrate alice --to-scratch big 2>&1")
        assert "mounted below /home/alice" in out, out
        machine.succeed("umount /home/alice/mnt && rmdir /home/alice/mnt")
        out = machine.fail("entity-storage-migrate alice 2>&1")
        assert "does not fit into 32M" in out and "big" in out, out
        out = machine.succeed("entity-storage-migrate alice --to-scratch big --to-scratch work/data --dry-run 2>&1")
        assert "agent-alice.service" in out and "alice-echo.socket" in out, out
        machine.fail("zfs list tpool/root/home/alice")
        machine.succeed("systemctl is-active agent-alice.service")

    with subtest("a process in the home aborts after the stop and restores what was stopped"):
        machine.succeed("systemd-run --unit=holder -p WorkingDirectory=/home/alice ${pkgs.coreutils}/bin/sleep 600")
        out = machine.fail("entity-storage-migrate alice --to-scratch big --to-scratch work/data 2>&1")
        assert "processes still use /home/alice" in out, out
        machine.succeed("systemctl stop holder")
        machine.fail("zfs list tpool/root/home/alice")
        machine.succeed("systemctl is-active agent-alice.service alice-echo.socket")
        machine.succeed("test -e /var/lib/systemd/linger/alice")
        machine.wait_for_unit("user@1000.service")
        # Logins were refused meanwhile (account expired); the expiry is back.
        machine.succeed("chage -l alice | grep -E 'Account expires\\s*: never'")

    with subtest("migration"):
        out = machine.succeed("entity-storage-migrate alice --to-scratch big --to-scratch work/data 2>&1")
        print(out)
        assert "alice-echo.socket" in out and "user@1000.service" in out, out
        machine.succeed("chage -l alice | grep -E 'Account expires\\s*: never'")

    with subtest("layout, snapshot property, ownership"):
        assert source("/home/alice") == "tpool/root/home/alice"
        assert source("/home/alice/scratch") == "tpool/root/nobackup/scratch/alice"
        assert source("/home/alice/.cache") == "tpool/root/nobackup/scratch/alice/cache"
        assert source("/home/alice/.local/share/containers") == "tpool/root/nobackup/scratch/alice/containers"
        assert source("/home/alice/.local/state/sbox") == "tpool/root/nobackup/scratch/alice/sbox-state"
        machine.succeed("test \"$(zfs get -H -o value,source com.sun:auto-snapshot tpool/root/home/alice)\" = \"$(printf 'true\\tinherited from tpool/root')\"")
        machine.succeed("test \"$(zfs get -H -o value,source com.sun:auto-snapshot tpool/root/nobackup/scratch/alice/cache)\" = \"$(printf 'false\\tinherited from tpool/root/nobackup')\"")
        assert prop("refquota", "tpool/root/home/alice") == str(32 * 2**20)
        assert prop("quota", "tpool/root/nobackup/scratch/alice") == str(256 * 2**20)
        machine.succeed("test \"$(stat -c '%U %a' /home/alice)\" = 'alice 700'")
        machine.succeed("test \"$(stat -c '%U %a' /home/alice/scratch)\" = 'alice 700'")
        machine.succeed("test \"$(stat -c '%U %a' /home/alice/.cache)\" = 'alice 700'")
        machine.succeed("test -d /home/.premigrate-alice/big")
        machine.fail("test -e /home/.migrate-alice")

    with subtest("data, symlinks into scratch, special files"):
        assert machine.succeed(sums) == before
        machine.succeed("test \"$(readlink /home/alice/big)\" = scratch/big")
        machine.succeed("test \"$(readlink /home/alice/work/data)\" = ../scratch/work/data")
        machine.succeed("su alice -c 'cat /home/alice/big/blob /home/alice/scratch/notes > /dev/null'")
        machine.succeed("test \"$(stat -c %h /home/alice/work/proj/file)\" = 2")
        machine.succeed("test \"$(stat -c %u /home/alice/work/foreign)\" = 4242")
        machine.succeed("test -S /home/alice/work/sock")
        machine.succeed("test \"$(getfattr --only-values -n user.tag /home/alice/work/proj/file)\" = kept")
        machine.succeed("test \"$(stat -c %s /home/alice/work/sparse)\" = 1073741824")
        machine.succeed("test \"$(du -B1 /home/alice/work/sparse | cut -f1)\" -lt 1048576")
        machine.succeed("test \"$(stat -c %U /home/alice/scratch/work)\" = alice")

    with subtest("what was stopped runs again"):
        machine.succeed("systemctl is-active agent-alice.service alice-echo.socket")
        machine.wait_for_unit("user@1000.service")
        machine.succeed("test -e /var/lib/systemd/linger/alice")
        machine.fail("test -e /var/lib/entity-storage/stopped-alice")

    with subtest("limits: the home's refquota, not scratch, stops writes"):
        machine.fail("su alice -c 'dd if=/dev/urandom of=/home/alice/fill bs=1M count=64'")
        machine.succeed("rm -f /home/alice/fill")
        machine.succeed("su alice -c 'dd if=/dev/urandom of=/home/alice/scratch/fill bs=1M count=64'")
        machine.succeed("rm -f /home/alice/scratch/fill")

    with subtest("reconciler is idempotent and the tool will not run twice"):
        machine.succeed("systemctl restart entity-storage.service")
        machine.succeed("systemctl restart entity-storage.service")
        log = last_run()
        assert "alice: unchanged" in log and "carol: unchanged" in log, log
        machine.fail("entity-storage-migrate alice")

    with subtest("reboot: everything mounts again, nothing changes"):
        machine.shutdown()
        machine.start()
        machine.wait_for_unit("multi-user.target")
        machine.succeed("systemctl is-active entity-storage.service")
        assert "alice: unchanged" in last_run()
        assert source("/home/alice/.local/share/containers") == "tpool/root/nobackup/scratch/alice/containers"
        machine.wait_for_unit("agent-alice.service")
        machine.wait_for_unit("user@1000.service")
        assert machine.succeed(sums) == before

    with subtest("finalize"):
        machine.succeed("entity-storage-migrate --finalize alice")
        machine.fail("test -e /home/.premigrate-alice")
        machine.fail("entity-storage-migrate --finalize alice")

    with subtest("switch: a quota change applies, a newly listed user's home is not shadowed"):
        cursor = machine.succeed("journalctl -n0 --show-cursor | sed -n 's/^-- cursor: //p'").strip()
        machine.execute("/run/current-system/specialisation/changed/bin/switch-to-configuration test")
        # Every run of this switch: dan's refusal fails the unit in
        # sysinit-reactivation, and the switch's start phase runs it again.
        switch_log = machine.succeed(f"journalctl -o cat -u entity-storage.service --after-cursor='{cursor}'")
        assert "alice: set refquota=48M" in switch_log, switch_log
        assert "dan: REFUSED: /home/dan is not empty" in switch_log, switch_log
        assert prop("refquota", "tpool/root/home/alice") == str(48 * 2**20)
        machine.fail("zfs list tpool/root/home/dan")
        machine.succeed("test \"$(cat /home/dan/keep)\" = mine")

    with subtest("switch: a new user gets the datasets before tmpfiles and her service write the home"):
        # Had tmpfiles-resetup or agent-erin run first, /home/erin would no
        # longer be empty and erin would be refused like dan.
        assert "erin: created tpool/root/home/erin" in switch_log, switch_log
        assert "erin: REFUSED" not in switch_log, switch_log
        assert source("/home/erin") == "tpool/root/home/erin"
        assert source("/home/erin/scratch") == "tpool/root/nobackup/scratch/erin"
        machine.succeed("systemctl is-active agent-erin.service")
        # What tmpfiles and the service wrote is on her dataset, not
        # hidden below it on the parent.
        machine.succeed("test -d /home/erin/hermes/workspace && test -e /home/erin/hermes/state")
        machine.succeed("test \"$(stat -c %d /home/erin)\" = \"$(stat -c %d /home/erin/hermes/state)\"")
        machine.succeed("test \"$(stat -c '%U %a' /home/erin)\" = 'erin 700'")

    with subtest("scratch age-out: whole idle entries only, no symlinks, no other mounts"):
        s = "/home/carol/scratch"
        machine.succeed(
            f"su carol -c 'mkdir -p {s}/old/a/b {s}/live/a {s}/withmnt/m {s}/mnt-top {s}/.hidden-old"
            f" && echo x > {s}/old/a/b/f && echo x > {s}/live/a/f && echo x > {s}/oldfile"
            f" && echo x > {s}/.hidden-old/f && echo x > {s}/withmnt/f'",
            # Outside scratch, reached only through symlinks.
            "mkdir -p /srv/outside && echo keep > /srv/outside/f",
            f"ln -s /srv/outside {s}/link-out && ln -s /srv/outside/f {s}/old/a/link-f",
            "su carol -c 'echo cached > /home/carol/.cache/old'",
            # A mount below an entry, and an entry that is a mount itself.
            f"mount -t tmpfs none {s}/withmnt/m && echo x > {s}/withmnt/m/f",
            f"mount -t tmpfs none {s}/mnt-top && echo x > {s}/mnt-top/f",
            # A mount below a path with a blank (findmnt escapes it).
            f"su carol -c 'mkdir -p \"{s}/sp ace/m\" && echo x > \"{s}/sp ace/f\"'",
            f"mount -t tmpfs none \"{s}/sp ace/m\" && echo x > \"{s}/sp ace/m/f\"",
        )
        # 40 days on: everything above is idle now; one file in live is
        # touched again. ctime follows the clock, so it can't be faked. The
        # timer would catch up at once (Persistent): the test starts it.
        machine.succeed("systemctl stop scratch-age-out.timer")
        machine.succeed("date -s \"$(date -d '+40 days')\"")
        machine.succeed(f"su carol -c 'echo again > {s}/live/a/new'")

        out = machine.succeed("entity-storage-scratch-age-out --dry-run carol 2>&1")
        print(out)
        assert f"WOULD DELETE {s}/old " in out and f"WOULD DELETE {s}/oldfile " in out, out
        assert f"{s}/live " not in out, out
        machine.succeed(f"test -e {s}/old/a/b/f")

        machine.succeed("systemctl start scratch-age-out.service")
        # journald may lag the unit's exit: wait for its last line.
        jlog = machine.wait_until_succeeds(
            "journalctl -o cat -t scratch-age-out | grep -q '^carol: deleted [0-9]* entries'"
            " && journalctl -o cat -t scratch-age-out", timeout=30)
        print(jlog)
        assert f"carol: deleted {s}/old size=" in jlog and "newest=" in jlog, jlog
        machine.fail(f"test -e {s}/old")
        machine.fail(f"test -e {s}/oldfile")
        machine.fail(f"test -e {s}/.hidden-old")
        machine.fail(f"test -L {s}/link-out")
        # Kept: the tree with one recent file, whole; symlink targets; other
        # filesystems below or at an entry; scratch's child datasets.
        machine.succeed(f"test -e {s}/live/a/f && test -e {s}/live/a/new")
        machine.succeed("test \"$(cat /srv/outside/f)\" = keep")
        machine.succeed(f"test -e {s}/withmnt/f && test -e {s}/withmnt/m/f && test -e {s}/mnt-top/f")
        assert f"KEPT (another filesystem below): {s}/withmnt" in jlog, jlog
        machine.succeed(f"test -e \"{s}/sp ace/f\" && test -e \"{s}/sp ace/m/f\"")
        assert any("KEPT (another filesystem below)" in l and "ace" in l for l in jlog.splitlines()), jlog
        machine.fail("entity-storage-scratch-age-out --dry-run --days 0 carol")
        machine.succeed("test -e /home/carol/.cache/old")
        assert source("/home/carol/scratch") == "tpool/root/nobackup/scratch/carol"

    with subtest("a user racing symlinks into her home never gets root to chown outside it"):
        # carol swaps directories the reconciler works on for symlinks to
        # /etc, in tight loops, while root reconciles her again and again:
        # ~/.local/state (moved aside, then absent <-> symlink: the
        # creation of an intermediate) and ~/.local/share (atomically
        # exchanged with a symlink: the chown of the containers mount
        # point below it). Path-based code hands her /etc or
        # /etc/containers within a few runs.
        machine.succeed(
            "mkdir -p /etc/containers",
            "su carol -c 'mv /home/carol/.local/state /home/carol/.local/state.x'",
            "systemd-run --uid=carol --unit=racer -p WorkingDirectory=/home/carol/.local ${racer}",
        )
        machine.wait_until_succeeds("test -L /home/carol/.local/state || test -L /home/carol/.local/share", timeout=30)
        before_etc = machine.succeed("stat -c '%u %a' /etc /etc/containers")
        # The reconciler is not on PATH; the unit's own binary.
        r = machine.succeed("systemctl show -P ExecStart entity-storage.service | grep -o 'path=[^ ;]*' | cut -d= -f2").strip()
        out = machine.succeed(
            f"for i in $(seq 150); do {r} carol 2>&1 || true;"
            " if stat -c '%u' /etc /etc/containers | grep -qv '^0$'; then echo PWNED; break; fi; done"
        )
        machine.succeed("systemctl stop racer.service")
        after_etc = machine.succeed("stat -c '%u %a' /etc /etc/containers")
        assert "PWNED" not in out and after_etc == before_etc, f"{before_etc} -> {after_etc}"
        assert "carol: REFUSED" in out, out
        # Undone, carol reconciles cleanly again.
        machine.succeed(
            "cd /home/carol/.local && { [ ! -L share ] || { rm share && mv share.swap share; }; }",
            "cd /home/carol/.local && rm -rf state && mv state.x state",
            "cd /home/carol/.local && rm -rf state.d* share.swap",
        )
        machine.succeed(f"{r} carol")
        assert source("/home/carol/.local/share/containers") == "tpool/root/nobackup/scratch/carol/containers"
        assert source("/home/carol/.local/state/sbox") == "tpool/root/nobackup/scratch/carol/sbox-state"
        machine.succeed("test \"$(stat -c '%U %a' /home/carol/.local/share/containers)\" = 'carol 700'")

    with subtest("boot: scratch's datasets are mounted by the reconciler only (not zfs mount -a through a path)"):
        for ds in ["scratch/carol", "scratch/carol/cache", "scratch/alice/containers"]:
            assert prop("canmount", f"tpool/root/nobackup/{ds}") == "noauto", ds
  '';
}
