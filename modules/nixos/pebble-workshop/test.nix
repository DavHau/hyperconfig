# checks.pebble-workshop: Roman's Agave space with `pebbleWorkshop` (../spaces/pebble-workshop.nix) on a host with ZFS,
# everything done as his user in a unit with the limits of upstream's agent sandbox (internal/priv/sys/sandbox.go).
# The watch is a second emulated one behind the real pebble-link daemon and pebblectl; ./rig_phone.py stands in for the
# phone app (../pebble-link/e2e has the real one). Covers: make the project, change the example face, picture from the
# emulator, plan, apply, picture of the "real" watch, undo; the skill's link and the tenant's own version of it; the
# firmware directory's quota, its flags, the container's processors and swap limit; no firmware flash to a watch of
# another board. Not here: building PebbleOS (network, 4.6 GB of compiler) and `firmware try`; its rules are in
# ./test_workshop.py.
# The pictures are in the result.
{ pkgs, inputs }:
let
  inherit (pkgs) lib;
  keys = ../spaces/test-keys;
  daemonTest = import ../spaces/test-daemon.nix { inherit pkgs; };
  emulator = inputs.self.packages.x86_64-linux.pebble-emulator;
  server = ../pebble-link/server;
  python = pkgs.python3.withPackages (p: [
    p.aiohttp
    p.cryptography
  ]);
  link = "/run/pebble-link";
  secret = source: {
    inherit source;
    mode = "0400";
  };
  fake = name: secret (pkgs.writeText name "test ${name}\n");
in
pkgs.testers.runNixOSTest {
  name = "pebble-workshop";
  globalTimeout = 1200;
  node.specialArgs = { inherit inputs; };

  nodes.host =
    { nodes, config, ... }:
    {
      imports = [
        ../infra-space/test-clan-stub.nix
        ../spaces
        daemonTest.hostModule
      ];
      options.clan.core.settings = {
        machine.name = lib.mkOption { default = "som"; };
        directory = lib.mkOption { default = "/nonexistent"; };
      };
      config = {
        virtualisation.memorySize = 6144;
        virtualisation.cores = 4;
        virtualisation.emptyDiskImages = [ 2048 ];
        boot.supportedFilesystems = [ "zfs" ];
        networking.hostId = "8425e349";
        networking.nftables.enable = true;
        networking.useNetworkd = true;

        systemd.services.test-pool = {
          before = [ "space-pebble-firmware-agave-roman.service" ];
          requiredBy = [ "space-pebble-firmware-agave-roman.service" ];
          path = [ config.boot.zfs.package ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
          };
          script = "zpool list tpool || zpool create -O mountpoint=none tpool /dev/vdb";
        };

        hyper.spaces.agave-roman = {
          enable = true;
          address = nodes.host.networking.primaryIPv6Address;
          meshInterface = "eth1";
          adminKeys.dave = lib.trim (builtins.readFile (keys + "/admin.pub"));
          pebbleWorkshop = {
            enable = true;
            dataset = "tpool/pebble-firmware";
            quota = "100M";
            cpus = "1-3";
          };
          guestModules = [
            (
              { lib, ... }:
              {
                services.agave.installerIso = lib.mkForce null;
                environment.systemPackages = [
                  (pkgs.writeShellScriptBin "pebblectl" "exec ${python}/bin/python3 ${server}/pebblectl.py \"$@\"")
                ];
                systemd.tmpfiles.rules = [
                  "d ${link} 0755 t-infra t-infra -"
                  "d ${link}/control 0700 t-infra t-infra -"
                ];
                # the "real" watch and its link; started by the test
                systemd.services = lib.mapAttrs (_: s: {
                  environment = {
                    PEBBLE_EMU_PORT_BASE = "23044";
                    PEBBLE_EMU_STATE = "/run/rig-watch/state";
                  };
                  serviceConfig = {
                    User = "t-infra";
                    Restart = "on-failure";
                    RestartSec = 1;
                  }
                  // s;
                }) {
                  rig-watch = {
                    RuntimeDirectory = "rig-watch";
                    ExecStart = "${emulator}/bin/pebble-emu run --fresh";
                  };
                  rig-link = {
                    StateDirectory = "rig-link";
                    ExecStart = "${python}/bin/python3 ${server}/pebble_linkd.py --state /var/lib/rig-link --host watch.test --phone-socket ${link}/phone.sock --control-socket ${link}/control/control.sock";
                  };
                  rig-phone.ExecStart = "${emulator.phonePython}/bin/python3 ${./rig_phone.py} ${link}/phone.sock";
                };
              }
            )
          ];
        };

        clan.core.vars.generators.inference-api-key.files.token = { };
        environment.etc = {
          "test-vars/inference-api-key/token" = fake "p0-token";
          "test-vars/space-agave-roman-hostkey/ssh_host_ed25519_key" = secret (keys + "/hostkey-agave-roman");
          "test-vars/space-agave-roman-teamclaude/key" = fake "teamclaude";
          "test-vars/space-agave-roman-tenant-ssh/id_ed25519" = secret (keys + "/tenant-agave-roman");
          "test-vars/space-agave-roman-key-nas/id_ed25519" = secret (keys + "/key-nas-agave-roman");
          "test-vars/space-agave-roman-tenant-age/identity" = secret (
            pkgs.runCommand "test-tenant-age" { nativeBuildInputs = [ pkgs.age ]; } "age-keygen -pq=false -o $out"
          );
        };
      };
    };

  testScript = ''
    import json, shlex, time

    HOME = "/home/t-infra"
    P = f"{HOME}/fleet/pebble"
    MAIN = f"{P}/faces/example/src/c/main.c"
    root = "nixos-container run agave-roman -- "

    def agent(cmd, code=0):
        """As the agent runs a command: upstream's transient unit, its name and limits."""
        rc, out = host.execute(
            "systemd-run -M agave-roman --unit=agave-agent --pipe --quiet --collect --wait --uid=t-infra --gid=t-infra"
            " -p MemoryMax=4G -p CPUWeight=50 -p TasksMax=512 -p ProtectSystem=strict -p ProtectHome=tmpfs"
            f" -p BindPaths={HOME} -p InaccessiblePaths=-/var/lib/agave -p PrivateTmp=yes -p NoNewPrivileges=yes"
            f" --working-directory={HOME} -E HOME={HOME} -E PATH=/run/current-system/sw/bin"
            f" /run/current-system/sw/bin/bash -c {shlex.quote(cmd)} 2>&1", timeout=400)
        print(out)
        if rc != code:
            load("at the failure:")
        assert rc == code, (cmd, rc, out)
        return out

    def load(when):
        print(when, host.execute(
            "cat /proc/loadavg; grep -E 'usage_usec|throttled' /sys/fs/cgroup/machine.slice/container@agave-roman.service/cpu.stat;"
            " cat /proc/pressure/cpu; top -b -n1 -w 160 | head -20")[1])

    def keep(name, path):
        host.succeed(f"cp /var/lib/spaces/agave-roman/home/{path} /tmp/{name}.png 2>/dev/null || cp /var/lib/nixos-containers/agave-roman{HOME}/{path} /tmp/{name}.png")
        host.copy_from_machine(f"/tmp/{name}.png")
        return host.succeed(f"sha256sum < /tmp/{name}.png")

    # The test driver boots with clocksource=acpi_pm, where each reading leaves the VM. The emulated watch reads the
    # clock all the time: it was 5 times slower than on the host, on vit too slow to start.
    C = "/sys/devices/system/clocksource/clocksource0/current_clocksource"
    host.succeed(f"echo kvm-clock > {C} && grep -qx kvm-clock {C}")
    host.wait_for_unit("space-pebble-firmware-agave-roman.service", timeout=120)
    host.wait_until_succeeds("systemctl is-active container@agave-roman.service", timeout=180)
    host.wait_until_succeeds(root + "systemctl is-active pebble-workshop-skill.service", timeout=120)

    with subtest("the skill is linked, follows the system, and the tenant's own version is left alone"):
        S = f"{HOME}/.omp/agent/skills/pebble-watch"
        assert "name: pebble-watch" in agent(f"cat {S}/SKILL.md")
        agent(f"rm {S} && mkdir {S} && echo mine > {S}/SKILL.md")
        host.succeed(root + "systemctl restart pebble-workshop-skill.service")
        assert agent(f"cat {S}/SKILL.md").strip() == "mine"
        agent(f"mv {S} {HOME}/mine && ln -s {HOME}/mine {S}")
        host.succeed(root + "systemctl restart pebble-workshop-skill.service")
        assert agent(f"cat {S}/SKILL.md").strip() == "mine"
        # ./../spaces/agave/import.sh replaces the home and starts these again
        agent(f"rm {S}")
        host.succeed(root + "systemctl stop agave-setup.service", root + "systemctl start agave-setup.service")
        host.wait_until_succeeds(root + f"test -e {S}/SKILL.md", timeout=30)

    with subtest("limits: processors, a firmware directory with a quota, no KVM"):
        assert agent("nproc").strip() == "3"
        assert host.succeed("systemctl show -p MemorySwapMax --value container@agave-roman").strip() == str(2 * 1024**3)
        F = "/var/lib/pebble-firmware"
        agent(f"touch {F}/x && test ! -e /dev/kvm && ! touch /var/lib/x")
        opts = host.succeed("findmnt -no OPTIONS /var/lib/spaces/agave-roman/pebble-firmware")
        assert "nosuid" in opts and "nodev" in opts, opts
        out = agent(f"head -c 200M /dev/urandom > {F}/big; ls -l {F}/big; rm {F}/big")
        assert "quota" in out.lower(), out

    host.succeed(root + "systemctl start rig-watch rig-link")
    host.wait_until_succeeds(root + "env PEBBLE_EMU_PORT_BASE=23044 PEBBLE_EMU_STATE=/run/rig-watch/state ${emulator}/bin/pebble-emu wait --timeout 60", timeout=200)
    host.succeed(root + "systemctl start rig-phone")
    host.wait_until_succeeds(root + "pebblectl devices | grep -E '[0-9a-f]{64}'", timeout=60)
    key = next(iter(json.loads(host.succeed(root + "pebblectl devices"))["pending"]))
    host.succeed(root + f"pebblectl approve {key}")
    host.wait_until_succeeds(root + "pebblectl status", timeout=60)

    load("before the first build:")
    with subtest("the example face: emulator first, then the watch"):
        agent("pebble-workshop init")
        assert "not yet run" in agent("pebble-workshop apply", code=1)
        agent("pebble-workshop try example")
        first = keep("1-emulator", "fleet/pebble/shots/example.png")
        agent("pebble-workshop plan", code=4)  # something to apply
        agent("pebble-workshop apply")
        agent("pebble-workshop plan")
        agent("pebble-workshop shot")
        keep("2-watch", "fleet/pebble/shots/watch.png")

    with subtest("a change reaches the watch within minutes, and goes back"):
        t = time.monotonic()
        agent(f"sed -i 's/^#define BACKGROUND .*/#define BACKGROUND GColorDukeBlue/' {MAIN} && pebble-workshop try example")
        assert keep("3-emulator-changed", "fleet/pebble/shots/example.png") != first
        agent("pebble-workshop apply && pebble-workshop shot")
        seconds = time.monotonic() - t
        print(f"CHANGE ON THE WATCH AFTER {seconds:.0f} s")
        assert seconds < 300
        keep("4-watch-changed", "fleet/pebble/shots/watch.png")
        blue = json.loads(agent("pebblectl apps"))
        agent("pebble-workshop undo && pebble-workshop shot")
        keep("5-watch-back", "fleet/pebble/shots/watch.png")
        assert json.loads(agent("pebblectl apps")) != blue

    with subtest("the link offers firmware only through the checks"):
        out = agent("pebble-workshop firmware flash $(pebble-workshop firmware official) --owner-told", code=1)
        assert "unknown board qemu_emery" in out, out
        assert "gate passed" in agent("pebble-workshop firmware gate $(pebble-workshop firmware official)")

    with subtest("without its dataset the space still starts, and nothing can be written there"):
        host.succeed("systemctl stop container@agave-roman space-pebble-firmware-agave-roman", "zfs unmount tpool/pebble-firmware/agave-roman", "zpool export tpool")
        host.succeed("systemctl mask --runtime --now space-pebble-firmware-agave-roman", "systemctl start container@agave-roman", timeout=180)
        host.wait_until_succeeds(root + "systemctl is-active pebble-workshop-skill.service", timeout=120)
        agent("! touch /var/lib/pebble-firmware/x && pebble-workshop build example")
  '';
}
