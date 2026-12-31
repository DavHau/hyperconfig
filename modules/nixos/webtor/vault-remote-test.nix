# The vault's object storage on an NFS share (checks.x86_64-linux.webtor-vault-remote):
# ./vault-server.nix on a ZFS "bam" (pool `vault` on a scratch disk, the
# dataset made by its unit), ./vault-remote.nix on a "som", and versitygw
# at the version Webtor's image ships (1.7.0) as uid webtor with the share
# bound over its bucket directory, the way ./default.nix binds it into the
# container. The export is a test stand-in for ../vault-nfs-server.nix (the
# same NFSv4.2-only options, on the test VLAN instead of wg-vault).
# Covered: a 2 GB multipart upload in 50 MiB parts through the share
# (part files, the rename of the upload dir to .inprogress and the final
# link all across the mount), the object's checksum on the server, the
# final assemble as a ZFS block clone (bcloneused grows, the dataset not
# by a second copy); xattrs over the mount (versitygw's probe); a plain
# rename across the mount; the unmounted mountpoint refuses uid webtor, who
# cannot put a symlink in its place either (root's unit would follow it);
# the mount comes back by the remount timer; a dead server makes calls
# fail (soft) instead of hanging; the orphan sweep removes old .inprogress
# and stale upload dirs and keeps fresh ones, goes on past one it cannot
# delete (and fails), and deletes nothing of others through a symlink of
# uid webtor's.
# Not covered: Webtor's container itself (./restart-test.nix), wg-vault.
{ pkgs }:
let
  inherit (pkgs) lib;
  # Webtor's image (2.2.4) ships versitygw v1.7.0 (build 8a3dbcf9)
  versitygw = pkgs.versitygw.overrideAttrs (_: {
    version = "1.7.0";
    src = pkgs.fetchFromGitHub {
      owner = "versity";
      repo = "versitygw";
      tag = "v1.7.0";
      hash = "sha256-O3rXqg0wSAb4YXxgXqf42oo9sJinZhZ1U6e5WCnvo9I=";
    };
    vendorHash = "sha256-8WrGFLIoXmHQmyFGhOjBAFkaYZ1xhx0aldpyZULfAL4=";
    ldflags = [ "-X main.Version=v1.7.0" ];
    doInstallCheck = false;
  });
  # the account ./default.nix makes on som
  webtorUser = {
    users.users.webtor = {
      uid = 1227;
      group = "webtor";
      isSystemUser = true;
    };
    users.groups.webtor.gid = 1227;
  };
in
pkgs.testers.runNixOSTest {
  name = "webtor-vault-remote";
  globalTimeout = 1800;

  nodes.bam =
    { ... }:
    {
      imports = [
        # as on bam: no account webtor
        ./vault-server.nix
      ];
      boot.supportedFilesystems = [ "zfs" ];
      networking.hostId = "8425e349";
      # bam caps the ARC too (machines/bam/zfs.nix); uncapped, it took the
      # VM down (OOM) while the test hashed the 2 GB object
      boot.kernelParams = [ "zfs.zfs_arc_max=536870912" ];
      virtualisation = {
        memorySize = 3072;
        emptyDiskImages = [ 8192 ];
      };
      # the pool (bam: raidz2 of 4 disks, imported by zfs-import-vault)
      systemd.services.test-pool = {
        wantedBy = [ "multi-user.target" ];
        before = [ "webtor-vault-dataset.service" ];
        requiredBy = [ "webtor-vault-dataset.service" ];
        after = [ "systemd-udev-settle.service" ];
        path = [ pkgs.zfs ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          zpool list vault >/dev/null 2>&1 || zpool create -o feature@block_cloning=enabled -O mountpoint=none vault /dev/vdb
        '';
      };
      hyper.webtorVaultServer = {
        enable = true;
        quota = "6G";
      };
      # stand-in for ../vault-nfs-server.nix
      services.nfs.server = {
        enable = true;
        exports = "/vault 192.168.1.0/24(rw,crossmnt,no_subtree_check,no_root_squash)";
      };
      services.nfs.settings.nfsd = {
        vers3 = false;
        vers4 = true;
        "vers4.0" = false;
        "vers4.1" = false;
        "vers4.2" = true;
        udp = false;
      };
      networking.firewall.allowedTCPPorts = [ 2049 ];
      networking.nftables.enable = true;
      environment.systemPackages = [ pkgs.attr ];
    };

  nodes.som =
    { config, ... }:
    {
      imports = [
        ./vault-remote.nix
        webtorUser
      ];
      config = {
        hyper.webtor.vaultRemote = {
          enable = true;
          server = "bam";
        };
        virtualisation = {
          memorySize = 2048;
          diskSize = 6144;
          # replaces fileSystems in a test VM
          fileSystems.${config.hyper.webtor.vaultRemote.mountPoint} = config.hyper.webtor.vaultRemote.fileSystem;
        };
        # the container's /storage with the share over /storage/vault
        systemd.services.versitygw = {
          wantedBy = [ "multi-user.target" ];
          after = [ "webtor-vault-mountpoint.service" ];
          wants = [ "webtor-vault-mountpoint.service" ];
          environment = {
            ROOT_ACCESS_KEY_ID = "testkey";
            ROOT_SECRET_ACCESS_KEY = "testsecret0123456789";
          };
          serviceConfig = {
            User = "webtor";
            StateDirectory = "s3";
            # as ./default.nix's podman volume over /storage/vault
            BindPaths = [ "${config.hyper.webtor.vaultRemote.mountPoint}:/var/lib/s3/vault" ];
            ExecStart = "${versitygw}/bin/versitygw --port 127.0.0.1:8099 posix /var/lib/s3";
          };
        };
        environment.systemPackages = [
          pkgs.awscli2
          pkgs.attr
        ];
        environment.variables = {
          AWS_ACCESS_KEY_ID = "testkey";
          AWS_SECRET_ACCESS_KEY = "testsecret0123456789";
          AWS_DEFAULT_REGION = "us-east-1";
        };
      };
    };

  testScript =
    { nodes, ... }:
    let
      mp = nodes.som.hyper.webtor.vaultRemote.mountPoint;
    in
    ''
    start_all()
    bam.wait_for_unit("webtor-vault-dataset.service")
    bam.wait_for_unit("nfs-server.service")

    with subtest("bam: the dataset as specified"):
        props = bam.succeed("zfs get -H -o property,value recordsize,compression,xattr,com.sun:auto-snapshot,quota vault/webtor")
        print(props)
        for want in ["recordsize\t1M", "compression\toff", "xattr\tsa", "com.sun:auto-snapshot\tfalse", "quota\t6G"]:
            assert want in props, want
        assert bam.succeed("stat -c '%u %a' /vault/webtor").strip() == "1227 700"

    som.wait_for_unit("multi-user.target")
    som.wait_until_succeeds("systemctl start ${mp} && mountpoint -q ${mp}", timeout=120)
    som.succeed("systemctl restart webtor-vault-mountpoint.service versitygw.service")
    som.wait_for_open_port(8099)
    S3 = "aws --endpoint-url http://127.0.0.1:8099 "

    with subtest("xattrs and a rename across the mount, as uid webtor"):
        som.succeed("runuser -u webtor -- setfattr -n user.webtor -v probe ${mp}/.xattr-probe 2>&1 || (runuser -u webtor -- touch ${mp}/.xattr-probe && runuser -u webtor -- setfattr -n user.webtor -v probe ${mp}/.xattr-probe)")
        assert "probe" in som.succeed("runuser -u webtor -- getfattr -n user.webtor --only-values ${mp}/.xattr-probe")
        som.succeed("runuser -u webtor -- mkdir -p ${mp}/a ${mp}/b")
        som.succeed("runuser -u webtor -- mv ${mp}/.xattr-probe ${mp}/b/moved")
        bam.succeed("test -f /vault/webtor/b/moved")
        som.succeed("runuser -u webtor -- rm -rf ${mp}/a ${mp}/b")
        # 0700 uid webtor: no other uid writes there
        som.fail("runuser -u nobody -- touch ${mp}/x")

    with subtest("2 GB multipart upload in 50 MiB parts lands on bam as a block clone"):
        som.succeed("head -c 2147483648 /dev/urandom > /root/film && sha256sum /root/film | cut -d' ' -f1 > /root/film.sha")
        before = int(bam.succeed("zpool get -Hp -o value bcloneused vault").strip())
        som.succeed("aws configure set default.s3.multipart_chunksize 50MB && aws configure set default.s3.multipart_threshold 50MB && aws configure set default.s3.max_concurrent_requests 2")
        som.succeed(S3 + "s3api head-bucket --bucket vault")
        som.succeed(S3 + "s3 cp /root/film s3://vault/c798bb3a --no-progress", timeout=900)
        want = som.succeed("cat /root/film.sha").strip()
        got = bam.succeed("sha256sum /vault/webtor/c798bb3a | cut -d' ' -f1").strip()
        assert got == want, (got, want)
        after = int(bam.succeed("zpool get -Hp -o value bcloneused vault").strip())
        print(f"bcloneused {before} -> {after}")
        assert after - before > 1900 * 1024 * 1024, ("no block clone at the assemble", before, after)
        left = bam.succeed("find /vault/webtor/.sgwtmp/multipart -type f | wc -l").strip()
        assert left == "0", left
        som.succeed(S3 + "s3 cp s3://vault/c798bb3a - | sha256sum | grep -q " + want, timeout=600)

    with subtest("unmounted: the mountpoint is root's and refuses uid webtor"):
        som.succeed("systemctl stop versitygw.service")
        som.succeed("umount ${mp}")
        som.succeed("systemctl stop webtor-vault-remount.timer")
        som.succeed("systemctl restart webtor-vault-mountpoint.service")
        assert som.succeed("stat -c '%u %a' ${mp}").strip() == "0 755"
        som.fail("runuser -u webtor -- mkdir ${mp}/.sgwtmp-x")

    with subtest("uid webtor cannot turn root's mountpoint unit against another directory"):
        som.succeed("install -d -o nobody -g nogroup -m 0700 /var/lib/victim")
        print(som.execute("runuser -u webtor -- sh -c 'rmdir ${mp}; ln -sT /var/lib/victim ${mp}' 2>&1")[1])
        som.succeed("systemctl restart webtor-vault-mountpoint.service")
        got = som.succeed("stat -c '%U %a' /var/lib/victim").strip()
        assert got == "nobody 700", f"root changed the symlink's target to: {got}"
        assert som.succeed("stat -c '%F %u %a' ${mp}").strip() == "directory 0 755"
        # nor anybody else: root's mount, umount and stat use the path too
        som.succeed("d=${mp}; while [ $d != / ]; do d=$(dirname $d); [ $(stat -c %u $d) = 0 ] && [ -z \"$(find $d -maxdepth 0 -perm /022)\" ] || exit 1; done")

    with subtest("the remount timer brings the share back"):
        som.succeed("systemctl start webtor-vault-remount.timer")
        som.wait_until_succeeds("mountpoint -q ${mp}", timeout=180)
        som.succeed("test -f ${mp}/c798bb3a")

    with subtest("server gone: a call fails within a minute instead of hanging"):
        bam.succeed("nft add table inet t; nft add chain inet t in '{ type filter hook input priority -10; }'; nft add rule inet t in tcp dport 2049 drop")
        rc = som.execute("timeout 120 runuser -u webtor -- dd if=${mp}/c798bb3a of=/dev/null bs=1M count=8 skip=1500 iflag=direct")[0]
        assert rc not in (0, 124), rc
        bam.succeed("nft delete table inet t")
        som.wait_until_succeeds("runuser -u webtor -- stat ${mp}/c798bb3a", timeout=180)

    with subtest("orphan sweep"):
        mp = "/vault/webtor/.sgwtmp/multipart"
        # the .inprogress age is its rename (ctime), which cannot be set
        # back: make the old ones, then move the clock 2 days on
        bam.succeed(f"install -d -o 1227 {mp}/aa {mp}/bb {mp}/aa/old.etag-3.inprogress {mp}/bb/stale {mp}/bb/live")
        bam.succeed(f"head -c 1M /dev/zero > {mp}/aa/old.etag-3.inprogress/1 && head -c 1M /dev/zero > {mp}/bb/stale/1 && head -c 1M /dev/zero > {mp}/bb/live/1")
        bam.succeed(f"touch -d '-9 days' {mp}/bb/stale/1 {mp}/bb/stale {mp}/bb/live")
        bam.succeed("systemctl stop systemd-timesyncd.service || true; date -s '+2 days'")
        bam.succeed(f"install -d -o 1227 {mp}/aa/new.etag-3.inprogress")
        bam.succeed("systemctl start webtor-vault-sweep.service")
        bam.succeed(f"test ! -e {mp}/aa/old.etag-3.inprogress")
        bam.succeed(f"test -d {mp}/aa/new.etag-3.inprogress")
        bam.succeed(f"test ! -e {mp}/bb/stale")
        bam.succeed(f"test -d {mp}/bb/live")
        bam.succeed("test -f /vault/webtor/c798bb3a")
        print(bam.succeed("journalctl -u webtor-vault-sweep -o cat"))

    with subtest("orphan sweep: a directory it cannot delete does not keep the others, and fails it"):
        # root's directories with a file: uid webtor cannot empty them
        bam.succeed(f"for d in aa/a.stuck.inprogress bb/a.stuck; do install -d -o 0 {mp}/$d; touch {mp}/$d/1; install -d -o 1227 {mp}/''${{d%%/*}}/z.''${{d#*/a.}}; done")
        bam.succeed(f"touch -d '-9 days' {mp}/bb/a.stuck/1 {mp}/bb/a.stuck {mp}/bb/z.stuck")
        bam.succeed("date -s '+2 days'")
        bam.fail("systemctl start webtor-vault-sweep.service")
        bam.succeed(f"test -e {mp}/aa/a.stuck.inprogress/1 && test -e {mp}/bb/a.stuck/1")
        bam.succeed(f"test ! -e {mp}/aa/z.stuck.inprogress && test ! -e {mp}/bb/z.stuck")
        assert bam.succeed("journalctl -u webtor-vault-sweep -o cat").count("could not remove") == 2
        bam.succeed(f"rm -r {mp}/aa/a.stuck.inprogress {mp}/bb/a.stuck; systemctl start webtor-vault-sweep.service")

    with subtest("orphan sweep: a symlink of uid webtor's does not lead it to others' files"):
        bam.succeed("mkdir -p /srv/other/multipart/x/y.inprogress; echo keep > /srv/other/multipart/x/y.inprogress/f")
        bam.succeed("setpriv --reuid 1227 --regid 1227 --clear-groups sh -c 'cd /vault/webtor && mv .sgwtmp sgwtmp.x && ln -s /srv/other .sgwtmp'")
        bam.succeed("date -s '+2 days'")
        print(bam.execute("systemctl start webtor-vault-sweep.service")[0])
        bam.succeed("grep -qx keep /srv/other/multipart/x/y.inprogress/f")
  '';
}
