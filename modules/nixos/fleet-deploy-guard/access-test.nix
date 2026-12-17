# VM test (check agave-fleet-access) of what Agave's deploy role puts on
# every machine:
#  - ../agave-root-access.nix: Agave's tenant key is root only from
#    localhost (the tunnel), never from another address and never in the
#    unlocking initrd's keys; every localhost login is key-only, while a
#    user that takes a password from the LAN (Roman's `Match User` on nas,
#    reproduced here) still does from the LAN.
#  - ./default.nix as the real pre-switch check: a system no deploy claimed
#    is refused by switch-to-configuration, a claimed one switches, an
#    older claim afterwards is refused at the claim and its system at the
#    switch. The "GitHub" main is a bare repository on the target.
{ pkgs }:
let
  inherit (pkgs) lib;
  # test-only key pairs (../infra-space/test-keys, see its test.nix):
  # `brief` stands in for Agave's tenant key, `infra-space` for infra's
  keys = ../infra-space/test-keys;

  # a stand-in for the fleet-access module's inputs (clan vars): the
  # infra-space key file and Agave's key given directly
  common = {
    imports = [
      ../infra-space/fleet-access.nix
      ../agave-root-access.nix
    ];
    hyper.infraSpace.fleetAccess.keyFile = keys + "/infra-space.pub";
    hyper.agaveRootAccess.key = lib.trim (builtins.readFile (keys + "/brief.pub"));
    services.openssh.enable = true;
    services.openssh.settings.PasswordAuthentication = false;
  };
in
pkgs.testers.runNixOSTest {
  name = "agave-fleet-access";
  # the module reads options (clan) and inputs only through defaults we set
  node.specialArgs.inputs = { };

  nodes.target =
    { config, ... }:
    {
      imports = [
        common
        ./default.nix
      ];
      hyper.fleetDeployGuard.remote = "file:///srv/up.git";
      # Roman's password login on nas (machines/nas/users.nix), reproduced
      users.users.roman = {
        isNormalUser = true;
        password = "roman-pw";
      };
      security.pam.services.sshd.unixAuth = lib.mkForce true;
      services.openssh.extraConfig = ''
        Match User roman
        PasswordAuthentication yes
        Match all
        PasswordAuthentication no
      '';
      boot.initrd.network.ssh.hostKeys = [ ];
      system.switch.enable = true;
      environment.systemPackages = [
        pkgs.git
        pkgs.sshpass
      ];
      specialisation.claimed.configuration.environment.etc."generation".text = "claimed";
      specialisation.older.configuration.environment.etc."generation".text = "older";
      specialisation.unclaimed.configuration.environment.etc."generation".text = "unclaimed";
    };
  nodes.lan = {
    environment.systemPackages = [ pkgs.sshpass ];
  };

  testScript =
    { nodes, ... }:
    ''
      start_all()
      target.wait_for_unit("sshd.service")
      lan.wait_for_unit("multi-user.target")
      for m in (target, lan):
          m.succeed("install -m600 ${keys}/brief /root/agave")
      target.succeed("install -m600 ${keys}/infra-space /root/infra")
      opts = "-n -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes -o ConnectTimeout=10"

      with subtest("Agave's key: root from localhost (the tunnel) only"):
          target.succeed(f"ssh {opts} -i /root/agave root@127.0.0.1 true")
          target.succeed(f"ssh {opts} -i /root/agave root@::1 true")
          lan.fail(f"ssh {opts} -i /root/agave root@target true")
          # infra-space's key is unrestricted, as before
          target.succeed(f"ssh {opts} -i /root/infra root@target true")
          keyfile = target.succeed("cat /etc/ssh/authorized_keys.d/root")
          assert 'from="127.0.0.1,::1" ssh-ed25519' in keyfile, keyfile

      with subtest("never in the initrd's keys"):
          initrd = "${lib.concatStringsSep " " (map toString nodes.target.boot.initrd.network.ssh.authorizedKeyFiles)}"
          assert "agave" not in initrd, initrd

      with subtest("passwords: never from localhost, Roman's from the LAN still"):
          pw = "-n -o PreferredAuthentications=password,keyboard-interactive -o PubkeyAuthentication=no -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10"
          lan.succeed(f"sshpass -p roman-pw ssh {pw} roman@target true")
          target.fail(f"sshpass -p roman-pw ssh {pw} roman@127.0.0.1 true")
          target.fail(f"sshpass -p roman-pw ssh {pw} roman@::1 true")
          t = target.succeed("sshd -T -C user=roman,host=x,addr=127.0.0.1 | grep -i '^passwordauthentication'")
          assert t.strip().lower().endswith("no"), t

      with subtest("deploy guard: only claimed, never older, as a real pre-switch check"):
          A = target.succeed("readlink -f /run/current-system").strip()
          C = target.succeed(f"readlink -f {A}/specialisation/claimed").strip()
          O = target.succeed(f"readlink -f {A}/specialisation/older").strip()
          U = target.succeed(f"readlink -f {A}/specialisation/unclaimed").strip()
          target.succeed(
              "git init -q --bare -b main /srv/up.git",
              "git init -q -b main /tmp/w",
              "git -C /tmp/w -c user.name=t -c user.email=t@t commit -q --allow-empty -m one",
              "git -C /tmp/w -c user.name=t -c user.email=t@t commit -q --allow-empty -m two",
              "git -C /tmp/w push -q /srv/up.git main",
          )
          r1 = target.succeed("git -C /tmp/w rev-parse HEAD~1").strip()
          r2 = target.succeed("git -C /tmp/w rev-parse HEAD").strip()
          # an unclaimed system: refused by switch-to-configuration itself
          out = target.fail(f"{U}/bin/switch-to-configuration switch 2>&1")
          assert "no deploy claimed it" in out, out
          # claimed main: switches
          target.succeed(f"fleet-deploy-guard claim {C} {r2} hermes")
          target.succeed(f"{C}/bin/switch-to-configuration switch")
          target.succeed("grep -q claimed /etc/generation")
          target.succeed("fleet-deploy-guard release hermes")
          # an older main afterwards (the other deployer, late): refused twice
          rc, out = target.execute(f"fleet-deploy-guard claim {O} {r1} agave 2>&1")
          assert rc == 3, (rc, out)
          out = target.fail(f"{O}/bin/switch-to-configuration switch 2>&1")
          assert "no deploy claimed it" in out, out
          target.succeed("grep -q claimed /etc/generation")
          # looking (dry-activate) is always allowed
          target.succeed(f"{O}/bin/switch-to-configuration dry-activate")
    '';
}
