# VM test of the boot gate's reachability rule and the store check
# (check self-heal-boot-reach; docs/self-heal.md parts 3 and 7). One VM
# booted through systemd-boot, like ./boot-counting-test.nix; node `anchor`
# stands in for edi/sgp/bam (sshd on the test VLAN). Generations:
#   A = `machine` (healthy), G = `good` (healthy, another system),
#   X = `spare` (healthy, never booted: a leftover +2 entry),
#   D = `nodbus` (D-Bus config empty, as on vit 2026-12-16: sshd up, D-Bus
#       and logind down), V = `victim` (healthy, but a store file of its
#       closure is emptied before its boot entry is written),
#   R = `roaming` (a roaming laptop with every link down).
# Shortened gate: 30 s timeout, 2 s interval.
{ pkgs }:
let
  # the standalone script the deploy tools pipe to targets; in the VM's own
  # store (useBootLoader: no host store) via extraDependencies
  verifyScript = "${./verify-closure.sh}";
  base =
    { lib, ... }:
    {
      imports = [ ./default.nix ];
      virtualisation.useBootLoader = true;
      virtualisation.useEFIBoot = true;
      virtualisation.memorySize = 1024;
      boot.loader.systemd-boot.enable = true;
      boot.loader.efi.canTouchEfiVariables = true;
      system.switch.enable = true;
      nix.enable = true;
      environment.etc."machine-id".text = "1234567890abcdef1234567890abcdef\n";
      networking.hostName = lib.mkForce "target";
      networking.interfaces.eth0.useDHCP = true;
      services.openssh.enable = true;
      hyper.selfHeal = {
        enable = true;
        anchors = [ "anchor" ];
        anchorsPublic = [ ];
        internetProbes = [ ];
        bootHealth = {
          timeout = 30;
          interval = 2;
        };
        # no ncro/caches in the VM: a damaged path can't be re-fetched
        verifyClosure.substituters = [ "file:///nonexistent" ];
      };
    };
in
pkgs.testers.runNixOSTest {
  name = "self-heal-boot-reach";

  nodes.machine =
    { nodes, ... }:
    {
      imports = [ base ];
      system.extraDependencies = [ verifyScript ] ++ map (n: nodes.${n}.system.build.toplevel) [
        "good"
        "spare"
        "nodbus"
        "victim"
        "roaming"
      ];
    };

  nodes.good = {
    imports = [ base ];
    environment.etc."generation".text = "G\n";
  };

  nodes.spare = {
    imports = [ base ];
    environment.etc."generation".text = "X\n";
  };

  nodes.victim = {
    imports = [ base ];
    environment.etc."victim-marker".text = "this file is emptied by the test\n";
  };

  nodes.nodbus =
    { lib, pkgs, ... }:
    {
      imports = [ base ];
      # what vit booted: 0-byte system.conf/session.conf
      environment.etc."dbus-1".source = lib.mkForce (
        pkgs.runCommand "dbus-1-empty" { } ''
          mkdir $out
          touch $out/system.conf $out/session.conf
        ''
      );
    };

  nodes.roaming =
    { lib, pkgs, ... }:
    {
      imports = [ base ];
      hyper.selfHeal.roaming = true;
      networking.interfaces.eth0.useDHCP = lib.mkForce false;
      systemd.services.links-down = {
        wantedBy = [ "multi-user.target" ];
        after = [ "network.target" ];
        before = [ "selfheal-boot-healthy.service" ];
        serviceConfig.Type = "oneshot";
        path = [ pkgs.iproute2 ];
        script = "ip link set eth0 down; ip link set eth1 down";
      };
    };

  nodes.anchor = {
    services.openssh.enable = true;
    networking.firewall.allowedTCPPorts = [ 22 ];
  };

  testScript =
    { nodes, ... }:
    ''
      import datetime
      import json
      import re

      A = "${nodes.machine.system.build.toplevel}"
      G = "${nodes.good.system.build.toplevel}"
      X = "${nodes.spare.system.build.toplevel}"
      D = "${nodes.nodbus.system.build.toplevel}"
      V = "${nodes.victim.system.build.toplevel}"
      R = "${nodes.roaming.system.build.toplevel}"
      GUID = "4a67b082-0a4c-41cf-b6c7-440b29bb8c4f"

      def secs(n):
          return datetime.timedelta(seconds=n)

      def entry(gen):
          out = machine.succeed(f"grep -lE '^version (Generation )?{gen}( |$)' /boot/loader/entries/nixos-*.conf").split()
          assert len(out) == 1, out
          return out[0].rsplit("/", 1)[-1]

      def entry_id(gen):
          return re.sub(r"\+[0-9]+(-[0-9]+)?\.conf$", ".conf", entry(gen))

      def counter(gen):
          m = re.fullmatch(r"nixos-[0-9a-f]+((\+[0-9]+(-[0-9]+)?)?)\.conf", entry(gen))
          assert m, entry(gen)
          return m.group(1)

      def check(gen, want):
          got = counter(gen)
          assert got == want, f"generation {gen}: {entry(gen)}, want counter '{want}'"

      def loader_default():
          return machine.succeed(
              f"tail -c +5 /sys/firmware/efi/efivars/LoaderEntryDefault-{GUID} | tr -d '\\000'"
          ).strip()

      def current():
          return machine.succeed("readlink -f /run/current-system").strip()

      def events(kind):
          rc, o = machine.execute("cat /var/lib/selfheal/log.jsonl")
          return [e for e in (json.loads(x) for x in o.splitlines()) if e["event"] == kind] if rc == 0 else []

      def set_profile(gen_path):
          machine.succeed(f"nix-env -p /nix/var/nix/profiles/system --set {gen_path}")
          machine.succeed(f"{gen_path}/bin/switch-to-configuration boot")

      def reboot():
          machine.shutdown()
          machine.start()

      def rebooted_itself(timeout=240):
          machine.wait_for_shutdown(timeout=secs(timeout))
          machine.start()

      def up():
          machine.wait_for_unit("multi-user.target")

      def blessed_boot():
          machine.wait_for_unit("systemd-bless-boot.service", timeout=240)
          st = machine.succeed("$(dirname $(readlink -f $(command -v systemctl)))/../lib/systemd/systemd-bless-boot status").strip()
          assert st == "good", st

      anchor.start()
      anchor.wait_for_unit("sshd.service")
      machine.start()
      up()

      with subtest("(ii) healthy and reachable: blessed, the loader default moves to it"):
          blessed_boot()
          check(1, "")
          h = [e for e in events("boot-healthy")]
          assert h, "no boot-healthy"
          machine.wait_for_unit("selfheal-boot-default.service")
          assert loader_default() == entry_id(1), loader_default()
          out = machine.succeed("selfheal health --level boot")
          assert "reach" in out and "unit:dbus.service" in out, out
          set_profile(G)
          check(2, "+2")
          reboot()
          up()
          assert current() == G
          blessed_boot()
          check(2, "")
          machine.wait_for_unit("selfheal-boot-default.service")
          assert loader_default() == entry_id(2), loader_default()

      with subtest("anchor gone: not reachable, not blessed within the gate"):
          # gate judged without the anchor (health only, no reboot here)
          anchor.crash()
          rc, out = machine.execute("selfheal health --level boot")
          assert rc == 1 and "reach" in out and "not reached from outside" in out, out
          anchor.start()
          anchor.wait_for_unit("sshd.service")
          machine.wait_until_succeeds("selfheal health --level boot", timeout=60)

      with subtest("(i) broken D-Bus: not blessed, two restarts, back on the last BLESSED generation"):
          # a never-booted leftover entry newer than G: plain `default nixos-*`
          # would pick it; LoaderEntryDefault must send us back to G instead
          set_profile(X)  # generation 3, +2
          set_profile(D)  # generation 4, +2, preferred
          check(3, "+2")
          check(4, "+2")
          reboot()
          up()
          assert current() == D, current()
          machine.succeed("! systemctl is-active --quiet dbus.service")
          rebooted_itself()
          up()
          assert current() == D
          check(4, "+0-2")
          rebooted_itself()
          up()
          assert current() == G, f"fell back to {current()}, not the last blessed G"
          check(3, "+2")
          check(4, "+0-2")
          tried = [e for e in events("boot-unhealthy") if e.get("reboot") == "yes"]
          assert len(tried) == 2 and all("unit:dbus.service" in e["failing"] for e in tried), tried
          machine.succeed("systemctl is-active dbus.service")
          assert loader_default() == entry_id(2)

      with subtest("(iii) a corrupt store path of the new closure: no boot entry, refused"):
          marker = machine.succeed(f"readlink -f {V}/etc/victim-marker").strip()
          machine.succeed("mount -o remount,rw /nix/store")
          machine.succeed(f": > {marker}")
          before = machine.succeed("ls /boot/loader/entries | wc -l").strip()
          machine.succeed(f"nix-env -p /nix/var/nix/profiles/system --set {V}")
          rc, out = machine.execute(f"{V}/bin/switch-to-configuration boot 2>&1")
          print(out)
          assert rc != 0, "switch-to-configuration boot went through with a corrupt closure"
          assert "REBOOT-REFUSED-CORRUPT" in out, out
          after = machine.succeed("ls /boot/loader/entries | wc -l").strip()
          assert before == after, f"a boot entry was written: {before} -> {after}"
          machine.fail(f"grep -l 'init={V}/init' /boot/loader/entries/*.conf")
          machine.succeed("grep -x 'selfheal_store_corrupt 1' /run/selfheal/store-verify.prom")
          # the standalone script (what auto-deploy and deploy-parallel run) says the same, exit 9
          rc, out = machine.execute(f"VERIFY_CLOSURE_FORCE=1 bash ${verifyScript} {V} file:///nonexistent")
          assert rc == 9 and "REBOOT-REFUSED-CORRUPT" in out, (rc, out)
          # an intact closure passes
          rc, out = machine.execute(f"VERIFY_CLOSURE_FORCE=1 bash ${verifyScript} {R}")
          assert rc == 0, (rc, out)
          machine.succeed(f"nix-env -p /nix/var/nix/profiles/system --set {G}")

      with subtest("(iv) roaming laptop with every link down: blessed (no unattended reboot anyway)"):
          set_profile(R)
          gen = int(machine.succeed("readlink /nix/var/nix/profiles/system").split("-")[1])
          check(gen, "+2")
          reboot()
          up()
          assert current() == R
          machine.wait_until_fails("ip route show default | grep -q .", timeout=30)
          blessed_boot()
          check(gen, "")
          h = events("boot-healthy")[-1]
          assert h["entry"] == entry_id(gen), h
          out = machine.succeed("selfheal health --level boot")
          assert "offline (roaming, no uplink)" in out, out
    '';
}
