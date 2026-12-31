# The podman Webtor (./default.nix, container mode, som's shape) in a VM
# (checks.x86_64-linux.webtor-restart): the pinned self-hosted image as a
# fixed-output tarball, rootless podman as uid webtor with pasta, the
# database in `pgDataset` (the storage units on a real ZFS pool), clan vars
# made by their generator scripts, mullvad-egress/lan-front stubbed
# (./test-stub-options.nix). No internet: no torrent is fetched.
# Covered: first start answers 200 on the backend port and provision
# writes its rows; a cluster at the old place (stateDir/pgdata) moves into
# `pgDataset` at the next start with its rows; a unit restart stops the
# database's users and postgres cleanly first ("database system was shut
# down", never "not properly shut down"), takes seconds to stop, and Webtor
# answers 200 again within 60 s; a start whose READY from podman gets lost
# does not fail with 'protocol'; the vault's share (./vault-remote.nix, an NFS
# server "bam") dies while mounted: Webtor restarts without it, and the
# running container has it again once the server is back; uid webtor cannot
# turn root's storage units, nor `zfs mount -a` at boot, against another
# directory by a symlink; a home, directories and datasets from before the
# home was root's are taken over without an unmount; what cannot be repaired
# is refused with the repair; Webtor comes back after a reboot. 4K in the
# browser: inside the image the mounted content-transcoder (pkgs/webtor,
# FFmpeg 7+ on its PATH) runs with MAX_TRANSCODE_HEIGHT; a 2160p HEVC Main10
# PQ sample served from the container's /data gets POST /session passed
# through to a browser that declares UHD HEVC/PQ (the source probe answers:
# -data_dump_format), and the 1080p H.264 encode (writes segments) for one
# that declares nothing (no VAAPI in the VM: the software path).
# Not covered (live only): the tunnel, the port forward,
# how long a switch keeps Webtor down (stopIfChanged=false is plain NixOS
# semantics).
{ pkgs }:
let
  inherit (pkgs) lib;
  # the image ./default.nix pins (inputs bump: move hash with the digest)
  imageFile = pkgs.dockerTools.pullImage {
    imageName = "ghcr.io/webtor-io/self-hosted";
    imageDigest = "sha256:86ba8f83b6d19cc499db955adfdc956ad2f07b2cdffca075d2fb41bdf1d48083";
    finalImageName = "ghcr.io/webtor-io/self-hosted";
    finalImageTag = "test";
    os = "linux";
    arch = "amd64";
    hash = "sha256-3YYRWs8or8u/K9AkbP2CZSA0Zm+tUENVUUYwHTIdd/M=";
  };
  stubOptions = import ./test-stub-options.nix { inherit pkgs; };
  # 3 s of 2160p HEVC Main10, PQ/BT.2020 in the bitstream, with AAC
  uhdSample = pkgs.runCommand "webtor-uhd-sample.mkv" { nativeBuildInputs = [ pkgs.ffmpeg-headless ]; } ''
    ffmpeg -v error -f lavfi -i testsrc2=s=3840x2160:r=24 -f lavfi -i sine=f=440:r=48000 -t 3 \
      -c:v libx265 -preset ultrafast -pix_fmt yuv420p10le \
      -x265-params log-level=error:keyint=24:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc \
      -c:a aac -ac 2 $out
  '';
  # Run inside the container (the image's busybox sh, curl): the
  # transcoder's environment and FFmpeg, then two sessions on the sample,
  # which a store python serves in place of torrent-http-proxy.
  uhdCheck = pkgs.writeText "webtor-uhd-check.sh" ''
    set -eu
    . /etc/webtor/common.env
    t=http://127.0.0.1:$CONTENT_TRANSCODER_SERVICE_PORT
    pid=$(pgrep -f '^/app/content-transcoder' | head -1)
    tr '\0' '\n' < /proc/$pid/environ | grep -qx MAX_TRANSCODE_HEIGHT=1080
    ff=$(sed -n "s#^PATH='\(/nix/store/[^']*ffmpeg[^']*/bin\)'.*#\1#p" /app/content-transcoder | head -1)
    v=$("$ff/ffprobe" -version | head -1)
    echo "transcoder's $v"
    case "$v" in "ffprobe version 6."* | "") exit 1 ;; esac
    # the store is mounted in the container (default.nix): a store python serves
    (cd /data/uhd && ${pkgs.python3}/bin/python3 -m http.server -b 127.0.0.1 18099 >/dev/null 2>&1 &)
    i=0; until curl -sf -o /dev/null -r 0-0 http://127.0.0.1:18099/uhd.mkv; do i=$((i + 1)); [ $i -lt 30 ] || exit 1; sleep 1; done
    src='X-Source-Url: http://127.0.0.1:18099/uhd.mkv'
    a=$(curl -sf -X POST -H "$src" "$t/session?decode=hevc10,hevc10-2160,hdr-pq")
    echo "UHD browser: $a"
    echo "$a" | grep -q '"video_route":"passthrough"'
    echo "$a" | grep -q '"route_reason":"ok"'
    b=$(curl -sf -X POST -H "$src" "$t/session?decode=aac51")
    echo "no HEVC: $b"
    echo "$b" | grep -q '"video_route":"reencode"'
    id=$(echo "$b" | sed 's/.*"id":"\([0-9a-f]*\)".*/\1/')
    curl -sf "$t/session/$id/index.m3u8" | grep -q v0-1080.m3u8
    i=0
    until curl -sf "$t/session/$id/v0-1080.m3u8" | grep -q 'v0-1080-0.ts'; do
      i=$((i + 1)); [ $i -lt 120 ] || exit 1; sleep 1
    done
    echo UHD-OK
  '';
in
pkgs.testers.runNixOSTest {
  name = "webtor-restart";
  globalTimeout = 1800;
  node.specialArgs.inputs.hyperhermes.lib.mkAgentSkill = import ../../../hyperhermes/lib/agent-skill.nix;
  # stand-in for ./vault-server.nix and ../vault-nfs-server.nix
  nodes.bam = {
    systemd.tmpfiles.rules = [ "d /vault/webtor 0700 1227 1227" ];
    services.nfs.server = {
      enable = true;
      exports = "/vault/webtor 192.168.1.0/24(rw,no_subtree_check,no_root_squash)";
    };
    networking.nftables.enable = true;
    networking.firewall.allowedTCPPorts = [ 2049 ];
  };
  nodes.som =
    { config, ... }:
    let
      gens = config.clan.core.vars.generators;
      makeVars = lib.concatStrings (
        lib.mapAttrsToList (n: g: ''
          if [ ! -d /run/test-vars/${n} ]; then
            out=$(mktemp -d)
            (export out; PATH=${lib.makeBinPath (g.runtimeInputs or [ ])}:${pkgs.coreutils}/bin:${pkgs.bash}/bin; ${pkgs.writeShellScript "gen-${n}" g.script})
            chmod 0755 "$out"
            ${lib.concatStrings (
              lib.mapAttrsToList (
                f: fc: lib.optionalString (fc.owner or null != null) ''chown ${fc.owner} "$out"/${f}'' + "\n"
              ) g.files
            )}
            mv "$out" /run/test-vars/${n}
          fi
        '') gens
      );
    in
    {
      imports = [
        stubOptions
        ./default.nix
      ];
      disabledModules = [ ../lan-front ];
      virtualisation = {
        memorySize = 4096;
        diskSize = 8192;
        cores = 4;
        emptyDiskImages = [ 4096 ];
        # replaces fileSystems in a test VM
        fileSystems.${config.hyper.webtor.vaultRemote.mountPoint} = config.hyper.webtor.vaultRemote.fileSystem;
      };
      hyper.webtor = {
        enable = true;
        publicHost = "webtor.example";
        dataDataset = "tpool/data";
        stateDataset = "tpool/state";
        pgDataset = "tpool/pg";
        dataQuota = "2G";
        vaultRemote = {
          enable = true;
          server = "bam";
        };
      };
      # the tarball's tag (som pulls the pinned digest)
      virtualisation.oci-containers.containers.webtor = {
        image = lib.mkForce "ghcr.io/webtor-io/self-hosted:test";
        inherit imageFile;
      };
      # podman sends systemd nothing: as if its message were lost
      specialisation.ready-lost.configuration.virtualisation.oci-containers.containers.webtor.extraOptions =
        [ "--sdnotify=ignore" ];
      boot.supportedFilesystems = [ "zfs" ];
      boot.kernelParams = [ "zfs.zfs_arc_max=268435456" ];
      networking.hostId = "8425e349";
      # as som's pool: imported (nothing mounted yet) before zfs-mount.service
      systemd.services.test-pool = {
        wantedBy = [ "zfs-import.target" ];
        before = [
          "zfs-import.target"
          "zfs-mount.service"
        ];
        requiredBy = map (n: "webtor-storage-${n}.service") [ "data" "state" "pg" ];
        # this early nothing else waits for the zfs module and /dev/vdb
        after = [
          "systemd-modules-load.service"
          "systemd-udev-settle.service"
        ];
        wants = [ "systemd-udev-settle.service" ];
        unitConfig.DefaultDependencies = false;
        path = [ pkgs.zfs ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = "zpool list tpool || zpool import -N -f tpool || zpool create -O mountpoint=none tpool /dev/vdb";
      };
      systemd.services.test-vars = {
        wantedBy = [ "multi-user.target" ];
        before = [ "podman-webtor.service" ];
        requiredBy = [
          "podman-webtor.service"
          "webtor-provision.service"
        ];
        path = [ pkgs.coreutils ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          set -eu
          install -d -m 0755 /run/test-vars
          ${makeVars}
        '';
      };
      # pasta copies the VM's LAN address and route, as som's
      networking.defaultGateway = "192.168.1.254";
      networking.nftables.enable = true;
      networking.firewall.enable = false;
      environment.systemPackages = [ pkgs.curl ];
    };

  testScript = ''
    import time

    def wait_200(limit):
        t0 = time.monotonic()
        som.wait_until_succeeds(
            "test \"$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:3341/)\" = 200",
            timeout=limit,
        )
        return time.monotonic() - t0

    def psql(q):
        return som.succeed(
            f"echo \"{q}\" | runuser -u webtor -- env HOME=/var/lib/webtor XDG_RUNTIME_DIR=/run/user/1227 "
            "podman exec -i webtor su -s /bin/sh postgres -c 'psql -d app -tA'"
        ).strip()

    def since(cursor):
        return som.succeed(f"journalctl -u podman-webtor --after-cursor='{cursor}' -o cat")

    def cursor():
        return som.succeed("journalctl -u podman-webtor -n 0 --show-cursor -o cat | sed -n 's/^-- cursor: //p'").strip()

    start_all()
    bam.wait_for_unit("nfs-server.service")
    som.wait_for_unit("test-vars.service")
    som.wait_for_unit("podman-webtor.service", timeout=600)
    wait_200(600)
    som.wait_for_unit("webtor-provision.service", timeout=600)

    with subtest("provision: the tokens are in the database in pgDataset"):
        assert psql("SELECT name FROM access_token ORDER BY name").split() == ["hermes-agents", "stremio"]
        som.succeed("test -s /var/lib/webtor/pg/data/PG_VERSION")
        som.fail("test -e /var/lib/webtor/state/pgdata/PG_VERSION")

    with subtest("S3 store: the running versitygw has no O_TMPFILE (./s3-env.nix)"):
        som.wait_until_succeeds(
            "tr '\\0' '\\n' < /proc/$(pgrep -f '^/app/versitygw' | head -1)/environ | grep -qx VGW_DISABLE_OTMP=true",
            timeout=60,
        )

    with subtest("migration: a cluster at the old place moves into pgDataset"):
        som.succeed("systemctl stop podman-webtor.service")
        som.succeed("mv /var/lib/webtor/pg/data /var/lib/webtor/state/pgdata && install -d -o webtor -g webtor -m 0700 /var/lib/webtor/pg/data")
        c = cursor()
        som.succeed("systemctl start podman-webtor.service")
        wait_200(120)
        som.succeed("test -s /var/lib/webtor/pg/data/PG_VERSION && test -s /var/lib/webtor/state/pgdata.moved/PG_VERSION")
        assert psql("SELECT count(*) FROM access_token") == "2"
        log = since(c)
        assert "moving the database cluster" in log, log[-3000:]
        assert "database system was shut down at" in log, log[-3000:]

    with subtest("a restart ends podman's old pause process (its stale resolv.conf breaks image pulls)"):
        pause = "cat /run/user/1227/libpod/tmp/pause.pid"
        old = som.succeed(pause).strip()
        som.succeed("systemctl restart podman-webtor.service")
        wait_200(60)
        new = som.succeed(pause).strip()
        assert old != new, old
        som.fail(f"test -e /proc/{old}")

    with subtest("restart: clean postgres shutdown, 200 again within 60 s"):
        for _ in range(2):
            c = cursor()
            t0 = time.monotonic()
            som.succeed("systemctl restart podman-webtor.service")
            stop_start = time.monotonic() - t0
            up = wait_200(60)
            log = since(c)
            print(f"restart took {stop_start:.1f} s, 200 after {up:.1f} s more")
            assert "not properly shut down" not in log, log[-4000:]
            assert "database system is shut down" in log, log[-4000:]
            # only pg_ctl -m fast (stopInside) logs this; s6's SIGTERM is "smart"
            assert "received fast shutdown request" in log, log[-4000:]
            assert "database system was shut down at" in log, log[-4000:]
            assert "stopping postgres in the container failed" not in log, log[-4000:]
            assert stop_start < 60, stop_start

    with subtest("the vault's share dies while mounted: Webtor restarts without it, and gets it back"):
        # the last mount on the path, as the container's processes see it
        inside = (
            "runuser -u webtor -- env HOME=/var/lib/webtor XDG_RUNTIME_DIR=/run/user/1227 "
            "podman exec webtor sh -c \"grep ' /storage/vault ' /proc/self/mountinfo | tail -1\""
        )
        som.wait_until_succeeds("mountpoint -q /var/lib/webtor-vault", timeout=180)
        som.wait_until_succeeds(f"{inside} | grep -q nfs4", timeout=30)
        bam.succeed("touch /vault/webtor/film")
        bam.succeed("nft add table inet t; nft add chain inet t in '{ type filter hook input priority -10; }'; nft add rule inet t in tcp dport 2049 drop")
        som.fail("timeout 60 stat -f /var/lib/webtor-vault")
        c = cursor()
        som.succeed("systemctl restart podman-webtor.service", timeout=300)
        wait_200(120)
        log = since(c)
        som.succeed("journalctl -u webtor-vault-mountpoint -o cat | grep 'does not answer: detached'")
        assert "Failed with result" not in log, log[-4000:]
        som.fail("grep -q ' /var/lib/webtor-vault ' /proc/self/mountinfo")
        assert "nfs4" not in som.succeed(inside)
        som.fail("runuser -u webtor -- touch /var/lib/webtor-vault/x")
        main = som.succeed("systemctl show -P MainPID podman-webtor.service").strip()
        bam.succeed("nft delete table inet t")
        som.wait_until_succeeds(f"{inside} | grep -q nfs4", timeout=240)
        som.succeed(
            "runuser -u webtor -- env HOME=/var/lib/webtor XDG_RUNTIME_DIR=/run/user/1227 "
            "podman exec webtor test -e /storage/vault/film"
        )
        assert som.succeed("systemctl show -P MainPID podman-webtor.service").strip() == main

    with subtest("storage: datasets mounted with their quotas, webtor's own"):
        for d, q in [("data", 2), ("state", 100), ("pg", 20)]:
            assert som.succeed(f"findmnt -n -o SOURCE --mountpoint /var/lib/webtor/{d}").strip() == f"tpool/{d}"
            assert som.succeed(f"stat -c '%U %G %a' /var/lib/webtor/{d}").strip() == "webtor webtor 700"
            assert som.succeed(f"zfs get -H -p -o value quota tpool/{d}").strip() == str(q * 2**30)
        assert som.succeed("stat -c '%U %a' /var/lib/webtor/state/storage /var/lib/webtor/state/dump").split() == ["webtor", "700"] * 2

    with subtest("uid webtor cannot turn root's storage units against another directory"):
        def as_webtor(cmd):
            rc, out = som.execute(f"runuser -u webtor -- sh -c '{cmd}' 2>&1")
            print(cmd, "->", rc, out)
        def untouched(why):
            got = som.succeed("stat -c '%U %a' /var/lib/victim; cat /var/lib/victim/f; findmnt -n --mountpoint /var/lib/victim || true").split()
            assert got == ["nobody", "750", "keep"], f"{why}: root changed the symlink's target: {got}"
        som.succeed("install -d -o nobody -g nogroup -m 0750 /var/lib/victim; echo keep > /var/lib/victim/f")
        som.succeed("systemctl stop podman-webtor.service")
        # in the state dataset, webtor's own
        as_webtor("cd /var/lib/webtor/state && mv dump dump.x && ln -s /var/lib/victim dump")
        som.execute("systemctl restart webtor-storage-state.service")
        untouched("state/dump")
        som.succeed("rm /var/lib/webtor/state/dump; mv /var/lib/webtor/state/dump.x /var/lib/webtor/state/dump")
        # a mountpoint: also while mounted, from a mount namespace without it
        som.succeed("systemctl stop webtor-storage-data.service; zfs unmount tpool/data")
        som.succeed(
            "systemd-run --uid=webtor --unit=old-ns ${pkgs.util-linux}/bin/unshare -Urm --propagation private ${pkgs.runtimeShell} -c "
            "'PATH=${pkgs.coreutils}/bin; cd /var/lib/webtor; until [ -e /run/go ]; do sleep 0.2; done; mv data data.x && ln -s /var/lib/victim data; touch /tmp/old-ns-done'"
        )
        som.wait_until_succeeds("pgrep -u webtor -x sleep", timeout=30)
        som.succeed("systemctl start webtor-storage-data.service; touch /run/go")
        som.wait_until_succeeds("test -e /tmp/old-ns-done", timeout=30)
        som.execute("zfs unmount tpool/data; systemctl restart webtor-storage-data.service")
        untouched("data, replaced while mounted")
        som.execute("systemctl stop webtor-storage-data.service; zfs unmount tpool/data")
        as_webtor("cd /var/lib/webtor && rmdir data; ln -sT /var/lib/victim data")
        som.execute("systemctl start webtor-storage-data.service")
        untouched("data")
        # what a boot does
        som.execute("zfs unmount tpool/data; zfs mount -a")
        untouched("data, zfs mount -a")
        # a name that root has not made yet
        # (zfs mount -a above mounted nothing: noauto)
        som.fail("findmnt --mountpoint /var/lib/webtor/data")
        som.succeed("systemctl stop webtor-storage-data.service; rmdir /var/lib/webtor/data")
        as_webtor("ln -sT /var/lib/victim /var/lib/webtor/data")
        som.fail("systemctl start webtor-storage-data.service")
        untouched("data, not there before")
        som.succeed("rm /var/lib/webtor/data; systemctl reset-failed; systemctl start podman-webtor.service")
        wait_200(120)
        assert som.succeed("findmnt -n -o SOURCE --mountpoint /var/lib/webtor/data").strip() == "tpool/data"

    H = "/var/lib/webtor"

    def under_mounts(cmd):
        # webtor's home without what is mounted in it
        return som.succeed(f"unshare -m sh -c 'mount --bind {H} {H}; cd {H}; {cmd}'").strip()

    def mount_ids():
        return som.succeed(f"awk '$5 ~ \"^{H}/(data|state|pg)$\" {{ print $1, $5 }}' /proc/self/mountinfo | sort -k 2").strip()

    def canmount():
        return som.succeed("zfs get -H -o value canmount tpool/data tpool/state tpool/pg").split()

    def refused(why):
        som.execute("systemctl reset-failed webtor-storage-data.service")
        at = som.succeed("journalctl -n 0 --show-cursor -o cat | sed -n 's/^-- cursor: //p'").strip()
        som.fail("systemctl start webtor-storage-data.service")
        log = som.succeed(f"journalctl -u webtor-storage-data --after-cursor='{at}' -o cat")
        print(log)
        assert "REFUSED: " in log and why in log and "repair as root: " in log, log

    def data_unmounted():
        som.succeed(f"systemctl stop podman-webtor.service webtor-storage-data.service; zfs unmount tpool/data; rmdir {H}/data")

    with subtest("upgrade from webtor's own 0700 home: the datasets stay mounted, noauto, root's directories under them"):
        som.succeed("systemctl stop podman-webtor.service webtor-storage-{data,state,pg}.service")
        som.succeed("zfs set canmount=on tpool/data tpool/state tpool/pg")
        under_mounts("chown webtor:webtor data pg; chmod 0700 data pg; touch data/planted")
        som.succeed(f"chown webtor:webtor {H}; chmod 0700 {H}")
        ids = mount_ids()
        assert len(ids.splitlines()) == 3, ids
        som.succeed(f"systemd-tmpfiles --create --prefix={H}; systemctl start podman-webtor.service")
        wait_200(120)
        assert mount_ids() == ids, mount_ids()
        assert canmount() == ["noauto"] * 3
        assert under_mounts("stat -c \"%u %a\" data state pg").split() == ["0", "755"] * 3
        under_mounts("test -e data/planted")
        som.succeed("journalctl -u webtor-storage-data -o cat | grep 'holds files that the mount hides'")
        under_mounts("rm data/planted")

    with subtest("webtor's own directory at a mountpoint: replaced when empty, refused when not"):
        data_unmounted()
        som.succeed(f"runuser -u webtor -- mkdir {H}/data")
        som.succeed("systemctl start webtor-storage-data.service")
        assert under_mounts("stat -c \"%u %a\" data") == "0 755"
        data_unmounted()
        som.succeed(f"runuser -u webtor -- sh -c 'mkdir {H}/data; echo mine > {H}/data/f'")
        refused("not empty")
        assert som.succeed(f"cat {H}/data/f").strip() == "mine"
        # the repair it names
        som.succeed(f"mv -T {H}/data {H}/data.old; systemctl start podman-webtor.service")
        wait_200(120)
        som.succeed(f"test -e {H}/data.old/f; rm -r {H}/data.old")

    with subtest("something else mounted at a mountpoint, or a mount that only names it as its source"):
        data_unmounted()
        som.succeed(f"mkdir {H}/data; mount -t tmpfs tpool/data {H}/data")
        refused("something else is mounted")
        som.succeed(f"umount {H}/data; rmdir {H}/data")
        # the source is free text, in a user's FUSE mount too
        som.succeed(f"mkdir -p /mnt/spoof; mount -t tmpfs {H}/data /mnt/spoof; grep -qF ' {H}/data ' /proc/self/mountinfo")
        som.succeed(f"runuser -u webtor -- ln -sT /var/lib/victim {H}/data")
        refused("is not a directory")
        untouched("data, spoofed mountinfo")
        som.succeed("umount /mnt/spoof")

    with subtest("a symlink planted at a mountpoint: neither zfs mount -a nor a reboot follows it"):
        # a boot before the unit has set noauto does: found, refused, noauto now
        som.succeed("zfs set canmount=on tpool/data; zfs mount -a")
        assert som.succeed("findmnt -n -o SOURCE --mountpoint /var/lib/victim").strip() == "tpool/data"
        refused("is mounted at /var/lib/victim")
        assert canmount() == ["noauto"] * 3
        som.succeed("zfs unmount tpool/data")
        untouched("data, mounted there and unmounted")
        som.succeed("zfs mount -a")
        untouched("data, zfs mount -a, noauto")
        som.succeed("rm -f /run/go; sync")
        som.shutdown()
        som.start()
        som.wait_for_unit("zfs-mount.service")
        som.wait_until_succeeds("systemctl is-failed webtor-storage-data.service", timeout=300)
        som.wait_for_unit("webtor-storage-state.service")
        som.wait_for_unit("webtor-storage-pg.service")
        untouched("data, reboot")
        assert som.succeed("zfs get -H -o value mounted tpool/data tpool/state tpool/pg").split() == ["no", "yes", "yes"]
        refused("is not a directory")
        som.succeed(f"rm {H}/data; systemctl reset-failed; systemctl start podman-webtor.service")
        wait_200(120)

    with subtest("Webtor comes back after a reboot, its database too; as if from the generation before the home was root's"):
        som.succeed("systemctl stop podman-webtor.service; zfs set canmount=on tpool/data tpool/state tpool/pg")
        under_mounts("chown webtor:webtor data state pg")
        som.succeed(f"chown webtor:webtor {H}; chmod 0700 {H}; rm -f /run/go; sync")
        som.shutdown()
        som.start()
        wait_200(600)
        assert psql("SELECT count(*) FROM access_token") == "2"
        assert som.succeed("stat -c '%U %G %a' /var/lib/webtor").strip() == "root webtor 1770"
        assert canmount() == ["noauto"] * 3
        assert under_mounts("stat -c \"%u %a\" data state pg").split() == ["0", "755"] * 3
        for d in ["data", "state", "pg"]:
            assert som.succeed(f"findmnt -n -o SOURCE --mountpoint {H}/{d}").strip() == f"tpool/{d}"

    with subtest("podman's READY gets lost (a busy systemd at boot): the start succeeds all the same"):
        som.succeed("/run/current-system/specialisation/ready-lost/bin/switch-to-configuration test")
        c = cursor()
        som.succeed("systemctl restart podman-webtor.service")
        wait_200(120)
        assert "result 'protocol'" not in since(c), since(c)[-4000:]
        main = som.succeed("systemctl show -p MainPID --value podman-webtor.service").strip()
        assert som.succeed(f"cat /proc/{main}/comm").strip() == "conmon", main

    with subtest("4K: the mounted transcoder's FFmpeg 7+ probes, passes through, encodes to 1080p"):
        som.succeed("install -d -o webtor -g webtor /var/lib/webtor/data/uhd")
        som.succeed("install -o webtor -g webtor -m 0644 ${uhdSample} /var/lib/webtor/data/uhd/uhd.mkv")
        som.succeed("install -o webtor -g webtor -m 0755 ${uhdCheck} /var/lib/webtor/data/uhd/check.sh")
        out = som.succeed(
            "runuser -u webtor -- env HOME=/var/lib/webtor XDG_RUNTIME_DIR=/run/user/1227 "
            "podman exec webtor sh /data/uhd/check.sh"
        )
        print(out)
        assert "UHD-OK" in out, out
  '';
}
