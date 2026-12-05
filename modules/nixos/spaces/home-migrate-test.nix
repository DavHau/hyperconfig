# space-home-migrate (./home-migrate.sh): a space home with data, hard
# links, ACLs, xattrs, guest-uid owners and a block clone moves onto its
# own dataset byte for byte; a failed verify switches nothing; rollback
# and finalize. No container: the guest's unit is a stand-in service.
{ pkgs }:
pkgs.testers.runNixOSTest {
  name = "space-home-migrate";
  nodes.machine =
    { config, pkgs, ... }:
    {
      virtualisation.emptyDiskImages = [ 1024 ];
      boot.supportedFilesystems = [ "zfs" ];
      networking.hostId = "8425e349";
      environment.systemPackages = [
        pkgs.acl
        pkgs.attr
        (pkgs.writeShellApplication {
          name = "space-home-migrate";
          runtimeInputs = [
            config.boot.zfs.package
            config.systemd.package
            pkgs.coreutils
            pkgs.findutils
            pkgs.gawk
            pkgs.rsync
            pkgs.util-linux
          ];
          runtimeEnv.SPACES_HOME_DATASET = "tpool/root/nobackup/spaces";
          text = builtins.readFile ./home-migrate.sh;
        })
      ];
      # stands in for container@demo, with homeMount's switching refusal
      systemd.services."container@demo" = {
        path = [ config.boot.zfs.package ];
        preStart = ''
          ds=tpool/root/nobackup/spaces/demo
          if zfs list -H -o name "$ds" >/dev/null 2>&1 &&
            [ "$(zfs get -H -o value hyper:space-home-migrating "$ds")" = switching ]; then
            exit 1
          fi
        '';
        serviceConfig = {
          ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
        };
      };
    };
  testScript = ''
    machine.wait_for_unit("multi-user.target")
    machine.succeed(
      "zpool create -f -O mountpoint=none -O acltype=posixacl -O xattr=sa tpool /dev/vdb",
      # som: /var/lib/spaces is on the snapshotted root
      "zfs create -o mountpoint=/var/lib/spaces -o com.sun:auto-snapshot=true tpool/root",
      "zfs create -o com.sun:auto-snapshot=false -o mountpoint=none tpool/root/nobackup",
    )
    h = "/var/lib/spaces/demo/home"
    machine.succeed(
      f"install -d -m 0700 -o 1342242021 -g 1342242021 {h}",
      f"mkdir -p {h}/repo/.git {h}/.omp/profiles/afk/wt/t1/m",
      f"head -c 3000000 /dev/urandom > {h}/repo/big",
      f"cp --reflink=always {h}/repo/big {h}/.omp/profiles/afk/wt/t1/m/big",
      f"ln {h}/repo/big {h}/repo/big.hard",
      f"echo hi > {h}/repo/a && setfacl -m u:1000:r {h}/repo/a && setfattr -n user.x -v y {h}/repo/a",
      f"ln -s {h}/repo/a {h}/.omp/link",
      f"chown -R 1342242021:1342242021 {h}",
      f"truncate -s 50M {h}/sparse",
      # the self-bind homeMount sets before every start
      f"mount --bind {h} {h} && mount -o remount,bind,nosuid,nodev {h}",
    )
    before = machine.succeed(f"cd {h} && find . -printf '%p %y %U %G %m %s %l\\n' | sort && find . -type f -exec sha256sum {{}} + | sort -k2").strip()

    with subtest("presync while the guest runs, switch refused while it runs"):
        machine.succeed("systemctl start container@demo")
        machine.succeed("space-home-migrate demo presync")
        machine.succeed("test \"$(zfs get -H -o value hyper:space-home-migrating tpool/root/nobackup/spaces/demo)\" = yes")
        machine.fail("space-home-migrate demo switch")
        machine.succeed("systemctl stop container@demo")
        # a same-size rewrite in the same second after the presync
        machine.succeed(f"printf AAAA > {h}/same && chown 1342242021:1342242021 {h}/same && touch -d '2026-01-01 00:00:00.1' {h}/same")
        machine.succeed("space-home-migrate demo presync")
        machine.succeed(f"printf BBBB > {h}/same && touch -d '2026-01-01 00:00:00.7' {h}/same")
        # a refused switch (running unit) lifts its start block again
        machine.succeed("systemctl start container@demo")
        machine.fail("space-home-migrate demo switch")
        machine.succeed("test \"$(zfs get -H -o value hyper:space-home-migrating tpool/root/nobackup/spaces/demo)\" = yes")
        machine.succeed("systemctl stop container@demo")
        # while switching (as a crash leaves it), starts are refused
        machine.succeed("zfs set hyper:space-home-migrating=switching tpool/root/nobackup/spaces/demo")
        machine.fail("systemctl start container@demo")
        machine.succeed("zfs set hyper:space-home-migrating=yes tpool/root/nobackup/spaces/demo")

    with subtest("changes after the presync reach the copy; a failed verify switches nothing"):
        machine.succeed(f"echo late > {h}/late && chown 1342242021:1342242021 {h}/late")
        machine.succeed("space-home-migrate demo switch")
        machine.succeed(f"test \"$(findmnt -n -o SOURCE --mountpoint {h})\" = tpool/root/nobackup/spaces/demo")
        machine.succeed(f"test -d {h}.premigrate && test ! -e {h}.migrate")
        machine.succeed(f"test \"$(stat -c %u:%a {h})\" = 1342242021:700")
        machine.succeed("test \"$(zfs get -H -o value hyper:space-home-migrating tpool/root/nobackup/spaces/demo)\" = -")
        machine.succeed("test \"$(zfs get -H -o value com.sun:auto-snapshot tpool/root/nobackup/spaces/demo)\" = false")
        machine.succeed("test \"$(zfs get -H -o value setuid tpool/root/nobackup/spaces/demo)\" = off")
        machine.succeed(f"test \"$(cat {h}/late)\" = late")
        machine.succeed(f"test \"$(cat {h}/same)\" = BBBB")
        machine.succeed(f"rm {h}/late {h}.premigrate/late {h}/same {h}.premigrate/same")
        # no start was blocked for good
        machine.succeed("systemctl start container@demo && systemctl stop container@demo")
        after = machine.succeed(f"cd {h} && find . -printf '%p %y %U %G %m %s %l\\n' | sort && find . -type f -exec sha256sum {{}} + | sort -k2").strip()
        assert before == after, "content differs"
        machine.succeed(f"test \"$(stat -c %i {h}/repo/big)\" = \"$(stat -c %i {h}/repo/big.hard)\"")
        machine.succeed(f"getfacl -p {h}/repo/a | grep -q '^user:1000:r--'")
        machine.succeed(f"test \"$(getfattr --only-values -n user.x {h}/repo/a)\" = y")
        machine.succeed(f"test \"$(du -k {h}/sparse | cut -f1)\" -lt 1000")
        machine.succeed("space-home-migrate demo switch | grep -q 'already on'")

    with subtest("a refused rollback leaves a switched space startable"):
        machine.succeed("systemctl start container@demo")
        machine.fail("space-home-migrate demo rollback")
        machine.succeed("test \"$(zfs get -H -o value hyper:space-home-migrating tpool/root/nobackup/spaces/demo)\" = -")
        machine.succeed("systemctl stop container@demo")

    with subtest("rollback puts the old home back, also under a self-bind"):
        machine.succeed(f"mount --bind {h} {h}")
        machine.succeed("space-home-migrate demo rollback")
        machine.succeed(f"! mountpoint -q {h} || test \"$(findmnt -n -o SOURCE --mountpoint {h})\" != tpool/root/nobackup/spaces/demo")
        machine.succeed(f"test -f {h}/repo/big && test ! -e {h}.premigrate")
        machine.succeed("test \"$(zfs get -H -o value mountpoint tpool/root/nobackup/spaces/demo)\" = /var/lib/spaces/demo/home.migrate")

    with subtest("again, then finalize"):
        machine.succeed("space-home-migrate demo presync", "space-home-migrate demo switch", "space-home-migrate demo finalize")
        machine.succeed(f"test ! -e {h}.premigrate && test -f {h}/repo/big")
        machine.fail("space-home-migrate demo rollback")
  '';
}
