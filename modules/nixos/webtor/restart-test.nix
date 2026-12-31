# The podman Webtor (./default.nix, container mode, som's shape) in a VM
# (checks.x86_64-linux.webtor-restart): the pinned self-hosted image as a
# fixed-output tarball, rootless podman as uid webtor with pasta, the
# database in `pgDataset` (ZFS stood in by directories), clan vars made by
# their generator scripts, mullvad-egress/lan-front stubbed
# (./test-stub-options.nix). No internet: no torrent is fetched.
# Covered: first start answers 200 on the backend port and provision
# writes its rows; a cluster at the old place (stateDir/pgdata) moves into
# `pgDataset` at the next start with its rows; a unit restart stops the
# database's users and postgres cleanly first ("database system was shut
# down", never "not properly shut down"), takes seconds to stop, and Webtor
# answers 200 again within 60 s; a start whose READY from podman gets lost
# does not fail with 'protocol'; the vault's share (./vault-remote.nix, an NFS
# server "bam") dies while mounted: Webtor restarts without it, and the
# running container has it again once the server is back. 4K in the browser: inside the image the
# mounted content-transcoder (pkgs/webtor, FFmpeg 7+ on its PATH) runs with
# MAX_TRANSCODE_HEIGHT; a 2160p HEVC Main10 PQ sample served from the
# container's /data gets POST /session passed through to a browser that
# declares UHD HEVC/PQ (the source probe answers: -data_dump_format), and
# the 1080p H.264 encode (writes segments) for one that declares nothing
# (no VAAPI in the VM: the software path).
# Not covered (live only): the tunnel, the port forward, real ZFS quotas,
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
  stub = script: lib.mkForce {
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    inherit script;
  };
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
        # replaces fileSystems in a test VM
        fileSystems.${config.hyper.webtor.vaultRemote.mountPoint} = config.hyper.webtor.vaultRemote.fileSystem;
      };
      hyper.webtor = {
        enable = true;
        publicHost = "webtor.example";
        dataDataset = "test/webtor-data";
        stateDataset = "test/webtor";
        pgDataset = "test/webtor-pg";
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
      # ZFS stand-ins: the storage units only provide the mountpoints
      systemd.services.webtor-storage-data = stub "install -d -o webtor -g webtor -m 0700 /var/lib/webtor/data";
      systemd.services.webtor-storage-state = stub ''
        install -d -o webtor -g webtor -m 0700 /var/lib/webtor/state
        install -d -o webtor -g webtor -m 0700 /var/lib/webtor/state/storage /var/lib/webtor/state/dump
      '';
      systemd.services.webtor-storage-pg = stub "install -d -o webtor -g webtor -m 0700 /var/lib/webtor/pg";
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
        som.wait_until_succeeds("mountpoint -q /var/lib/webtor/vault", timeout=180)
        som.wait_until_succeeds(f"{inside} | grep -q nfs4", timeout=30)
        bam.succeed("touch /vault/webtor/film")
        bam.succeed("nft add table inet t; nft add chain inet t in '{ type filter hook input priority -10; }'; nft add rule inet t in tcp dport 2049 drop")
        som.fail("timeout 60 stat -f /var/lib/webtor/vault")
        c = cursor()
        som.succeed("systemctl restart podman-webtor.service", timeout=300)
        wait_200(120)
        log = since(c)
        som.succeed("journalctl -u webtor-vault-mountpoint -o cat | grep 'does not answer: detached'")
        assert "Failed with result" not in log, log[-4000:]
        som.fail("grep -q ' /var/lib/webtor/vault ' /proc/self/mountinfo")
        assert "nfs4" not in som.succeed(inside)
        som.fail("runuser -u webtor -- touch /var/lib/webtor/vault/x")
        main = som.succeed("systemctl show -P MainPID podman-webtor.service").strip()
        bam.succeed("nft delete table inet t")
        som.wait_until_succeeds(f"{inside} | grep -q nfs4", timeout=240)
        som.succeed(
            "runuser -u webtor -- env HOME=/var/lib/webtor XDG_RUNTIME_DIR=/run/user/1227 "
            "podman exec webtor test -e /storage/vault/film"
        )
        assert som.succeed("systemctl show -P MainPID podman-webtor.service").strip() == main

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
