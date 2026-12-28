# VM test (check agave-tunnel) of ./agave-tunnel.nix on a machine with
# ./ssh.nix (Dave's desktops: connection multiplexing for every ssh):
#  - the tunnel stays up: one ssh, in the foreground of the unit, a login
#    through the socket outlives several of the old restart cycles, and the
#    unit never restarts;
#  - a lost connection is logged as one and is back within seconds;
#  - an ssh that ends with status 0 is logged as that, not as a failure.
# The server stands in for the Agave guest: its sshd behind TLS on 443, the
# tunnel login with the forwarding part of agave's module.nix.
{ pkgs, agave }:
let
  inherit (pkgs) lib;
  # test-only key pairs: `brief` is the machine's tunnel key, `infra-space`
  # Agave's tenant key, `managed-host` the guest's host key
  keys = ./infra-space/test-keys;
  pub = name: lib.trim (builtins.readFile (keys + "/${name}.pub"));
  cert = pkgs.runCommand "agave-tunnel-test-cert" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    openssl req -x509 -newkey rsa:2048 -nodes -days 36500 -subj /CN=agave.davhau.com \
      -keyout key.pem -out cert.pem
    cat key.pem cert.pem > $out
  '';
in
pkgs.testers.runNixOSTest (
  { nodes, ... }:
  {
    name = "agave-tunnel";
    node.specialArgs.inputs = {
      inherit agave;
      clan-core.clanLib.getPublicValue =
        { generator, ... }:
        pub (if generator == "space-agave-fleet-hostkey" then "managed-host" else "infra-space");
    };

    nodes.server = {
      networking.firewall.allowedTCPPorts = [ 443 ];
      services.stunnel = {
        enable = true;
        servers.agave = {
          accept = 443;
          connect = 22;
          cert = "${cert}";
        };
      };
      services.openssh = {
        enable = true;
        hostKeys = [
          {
            path = "/etc/ssh/host_key";
            type = "ed25519";
          }
        ];
        settings.StreamLocalBindUnlink = true;
        extraConfig = ''
          Match User t-infra-tun
            AllowStreamLocalForwarding remote
            AllowTcpForwarding remote
            PermitListen none
            ForceCommand /run/current-system/sw/bin/false
        '';
      };
      environment.etc."ssh/host_key" = {
        source = keys + "/managed-host";
        mode = "0600";
      };
      environment.etc."tenant-key" = {
        source = keys + "/infra-space";
        mode = "0600";
      };
      environment.systemPackages = [ pkgs.socat ];
      users.groups.t-infra-tun = { };
      users.users.t-infra-tun = {
        isSystemUser = true;
        group = "t-infra-tun";
        useDefaultShell = true;
        openssh.authorizedKeys.keys = [ (pub "brief") ];
      };
      systemd.tmpfiles.rules = [ "d /run/agave/infra 0700 t-infra-tun t-infra-tun -" ];
    };

    nodes.desktop =
      { config, ... }:
      {
        imports = [
          ./agave-tunnel.nix
          ./ssh.nix
          ./infra-space/fleet-access.nix
        ];
        # stand-ins for clan's options the module reads
        options.clan.core = {
          vars.generators = lib.mkOption {
            type = lib.types.attrsOf lib.types.anything;
            default = { };
          };
          settings = lib.mkOption { type = lib.types.anything; };
        };
        config = {
          clan.core.settings = {
            directory = "/unused";
            machine.name = "desktop";
          };
          clan.core.vars.generators.agave-tunnel.files.id_ed25519.path = "/etc/tunnel-key";
          environment.etc."tunnel-key" = {
            source = keys + "/brief";
            mode = "0600";
          };
          hyper.infraSpace.fleetAccess.keyFile = keys + "/ca.pub";
          services.openssh.enable = true;
          networking.hosts.${nodes.server.networking.primaryIPAddress} = [ config.agave.tunnel.server ];
        };
      };

    testScript = ''
      unit = "agave-tunnel.service"
      sock = "/run/agave/infra/desktop.sock"
      through = (
          "ssh -F none -i /etc/tenant-key -o BatchMode=yes -o StrictHostKeyChecking=no "
          f"-o UserKnownHostsFile=/dev/null -o ProxyCommand='socat - UNIX-CONNECT:{sock}' root@desktop "
      )

      def show(prop):
          return desktop.succeed(f"systemctl show {unit} -p {prop} --value").strip()

      def journal():
          return desktop.succeed(f"journalctl -u {unit} -o cat --no-pager")

      start_all()
      server.wait_for_unit("sshd.service")
      server.wait_for_open_port(443)
      desktop.wait_for_unit("sshd.service")

      with subtest("the multiplexing defaults that broke it are in force here"):
          desktop.succeed("ssh -G agave.davhau.com | grep -ix 'controlmaster auto'")

      with subtest("root through the socket"):
          server.wait_until_succeeds(f"{through} true", timeout=120)

      with subtest("the tunnel stays up"):
          restarts, main = show("NRestarts"), show("MainPID")
          # one session through the tunnel, held longer than several cycles
          # of the old fault (5 s to 45 s each this early in the backoff)
          server.succeed(f"{through} sleep 60")
          print(journal())
          assert show("NRestarts") == restarts, "the unit restarted under a working tunnel"
          assert show("MainPID") == main
          desktop.succeed(f"pgrep -P {main} -x ssh")
          desktop.fail("ls /root/.ssh/control/* 2>/dev/null")

      with subtest("a lost connection is named and comes back"):
          # only what is logged from here on: a first dial before the server
          # was up logs the same line
          cursor = desktop.succeed("journalctl -n 0 --show-cursor | sed -n 's/^-- cursor: //p'").strip()
          assert cursor
          server.succeed("pkill -KILL -u t-infra-tun")
          desktop.wait_until_succeeds(
              f"journalctl -u {unit} -o cat --after-cursor='{cursor}' "
              "| grep 'connection failed or lost after .* (ssh status 255)'",
              timeout=60,
          )
          server.wait_until_succeeds(f"{through} true", timeout=60)

      with subtest("status 0 is told apart from a failure"):
          assert "status 0" not in journal()
          desktop.succeed(
              "printf '#!/bin/sh\\nexit 0\\n' > /root/stub && chmod +x /root/stub",
              "mount --bind /root/stub ${pkgs.openssh}/bin/ssh",
              "systemctl kill -s KILL agave-tunnel.service",
          )
          desktop.wait_until_succeeds(
              f"journalctl -u {unit} -o cat -p warning | grep 'ssh left with status 0'", timeout=60
          )
    '';
  }
)
