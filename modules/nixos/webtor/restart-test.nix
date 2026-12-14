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
# answers 200 again within 60 s.
# Not covered (live only): the tunnel, the port forward, real ZFS quotas,
# a switch-to-configuration run (stopIfChanged=false is plain NixOS
# semantics).
{ pkgs }:
let
  inherit (pkgs) lib;
  # the image ./default.nix pins (inputs bump: move hash with the digest)
  imageFile = pkgs.dockerTools.pullImage {
    imageName = "ghcr.io/webtor-io/self-hosted";
    imageDigest = "sha256:0aa8bff5ca4b7ef13290e87d3c45f442e56ecc6074350271ff60441afe56bfc0";
    finalImageName = "ghcr.io/webtor-io/self-hosted";
    finalImageTag = "test";
    os = "linux";
    arch = "amd64";
    hash = "sha256-H4pd8MecBjVtZwKjD7VJ01F4bJ7hJzAvYSUKinpe5vU=";
  };
  stubOptions = import ./test-stub-options.nix { inherit pkgs; };
  stub = script: lib.mkForce {
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    inherit script;
  };
in
pkgs.testers.runNixOSTest {
  name = "webtor-restart";
  globalTimeout = 1800;
  node.specialArgs.inputs.hyperhermes.lib.mkAgentSkill = import ../../../hyperhermes/lib/agent-skill.nix;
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
      };
      hyper.webtor = {
        enable = true;
        publicHost = "webtor.example";
        dataDataset = "test/webtor-data";
        stateDataset = "test/webtor";
        pgDataset = "test/webtor-pg";
      };
      # the tarball's tag (som pulls the pinned digest)
      virtualisation.oci-containers.containers.webtor = {
        image = lib.mkForce "ghcr.io/webtor-io/self-hosted:test";
        inherit imageFile;
      };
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

    som.wait_for_unit("test-vars.service")
    som.wait_for_unit("podman-webtor.service", timeout=600)
    wait_200(600)
    som.wait_for_unit("webtor-provision.service", timeout=600)

    with subtest("provision: the tokens are in the database in pgDataset"):
        assert psql("SELECT name FROM access_token ORDER BY name").split() == ["hermes-agents", "stremio"]
        som.succeed("test -s /var/lib/webtor/pg/data/PG_VERSION")
        som.fail("test -e /var/lib/webtor/state/pgdata/PG_VERSION")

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
  '';
}
