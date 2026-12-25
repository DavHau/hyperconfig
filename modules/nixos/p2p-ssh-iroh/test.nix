# The fallback SSH route (./default.nix) survives packets it can't accept.
#
# The server runs a fleet machine's serviceConfig (`unit`, so its
# dumbpipe too), with a throwaway key and without the restart. The
# client sends QUIC Initial packets with a random payload: about one in
# four gets past the reserved-bits check and then fails to authenticate,
# like a late packet of an aborted relay probe. dumbpipe 0.39.0
# (nixpkgs', while it has that) gets the same packets and must exit with
# status 0, which proves that they are the trigger. The connecting side
# is nixpkgs' dumbpipe, not the fleet's: the clan CLI brings its own as
# well.
{
  pkgs,
  unit,
}:
let
  inherit (pkgs) lib;
  sshKeys = import "${pkgs.path}/nixos/tests/ssh-keys.nix" pkgs;
  secret = pkgs.writeText "iroh-test-secret" (lib.concatStrings (lib.replicate 32 "17"));

  # dumbpipe before the fix, to show that the packets are the trigger.
  hasOld = lib.versionOlder pkgs.dumbpipe.version "0.40.0";

  junk = pkgs.writers.writePython3Bin "quic-junk" { flakeIgnore = [ "E501" ]; } ''
    import os
    import socket
    import sys

    host, port, count = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    for _ in range(count):
        body = os.urandom(1200)
        packet = bytes([0xC0 | os.urandom(1)[0] & 0x0F]) + b"\0\0\0\1"
        packet += b"\x08" + os.urandom(8) + b"\x08" + os.urandom(8) + b"\0"
        packet += (0x4000 | len(body)).to_bytes(2, "big") + body
        sock.sendto(packet, (host, port))
  '';
in
pkgs.testers.runNixOSTest {
  name = "p2p-ssh-iroh";
  globalTimeout = 900;

  containers.server = {
    networking.firewall.enable = false;
    services.openssh.enable = true;
    users.users.root.openssh.authorizedKeys.keys = [ sshKeys.snakeOilPublicKey ];
    environment.systemPackages = [ pkgs.iproute2 ];
    systemd.services.p2p-ssh-iroh = {
      wantedBy = [ "multi-user.target" ];
      after = [ "sshd.service" ];
      environment.RUST_LOG = "warn";
      serviceConfig = unit // {
        LoadCredential = "iroh-secret:${secret}";
        # An exit must show as one, not be papered over by a restart.
        Restart = "no";
      };
    };
    systemd.services.old = lib.mkIf hasOld {
      environment.IROH_SECRET = lib.concatStrings (lib.replicate 32 "23");
      serviceConfig = {
        ExecStart = "${lib.getExe pkgs.dumbpipe} listen-tcp --host 127.0.0.1:22";
        RemainAfterExit = true;
      };
    };
  };

  containers.client = {
    networking.firewall.enable = false;
    environment.systemPackages = [
      pkgs.dumbpipe
      pkgs.openssh
      junk
    ];
  };

  testScript = ''
    import re

    start_all()
    server.wait_for_open_port(22)
    client.wait_for_unit("multi-user.target")
    client.succeed("install -m 600 ${sshKeys.snakeOilPrivateKey} /root/key")


    def listening(unit):
        """Wait until the unit's dumbpipe listens; its ticket and IPv4 UDP ports."""
        server.wait_until_succeeds(f"journalctl -b -u {unit} -o cat | grep -q '^dumbpipe connect-tcp '", timeout=60)
        log = server.succeed(f"journalctl -b -u {unit} -o cat")
        ticket = re.findall(r"^dumbpipe connect-tcp (\S+)", log, re.M)[-1]
        pid = server.succeed(f"systemctl show -p MainPID --value {unit}").strip()
        sockets = server.succeed("ss -H -4 -u -l -n -p")
        ports = [line.split()[3].rsplit(":", 1)[1] for line in sockets.splitlines() if f"pid={pid}," in line]
        assert ports, sockets
        return ticket, ports


    def ssh(ticket, command):
        return (
            "timeout 60 ssh -F /dev/null -i /root/key -o BatchMode=yes -o StrictHostKeyChecking=no"
            f" -o ProxyCommand='dumbpipe connect {ticket}' root@server {command}"
        )


    ${lib.optionalString hasOld ''
      with subtest("the packets end dumbpipe 0.39.0 with status 0"):
          server.succeed("systemctl start old.service")
          _, ports = listening("old.service")
          for port in ports:
              client.succeed(f"quic-junk server {port} 200")
          server.wait_until_succeeds("test $(systemctl show -p SubState --value old.service) = exited", timeout=30)
          assert "ExecMainStatus=0" in server.succeed("systemctl show -p ExecMainStatus old.service")
    ''}

    with subtest("ssh works through the fleet's listener"):
        ticket, ports = listening("p2p-ssh-iroh.service")
        pid = server.succeed("systemctl show -p MainPID --value p2p-ssh-iroh.service").strip()
        client.wait_until_succeeds(ssh(ticket, "true"), timeout=120)

    with subtest("an open session and the listener survive the packets"):
        client.succeed("systemd-run --unit=session -E PATH " + ssh(ticket, "'touch /tmp/open; sleep 20; echo survived > /tmp/session'"))
        server.wait_until_succeeds("test -e /tmp/open", timeout=30)
        for port in ports:
            client.succeed(f"quic-junk server {port} 200")
        server.wait_until_succeeds("journalctl -b -u p2p-ssh-iroh.service -o cat | grep -q 'error accepting connection'", timeout=30)
        server.wait_until_succeeds("grep -q survived /tmp/session", timeout=60)

    with subtest("a new connection works afterwards, same process"):
        client.succeed(ssh(ticket, "true"))
        assert server.succeed("systemctl show -p MainPID --value p2p-ssh-iroh.service").strip() == pid

    with subtest("sshd still refuses a client without an authorized key"):
        client.succeed("mv /root/key /root/authorized; ssh-keygen -q -t ed25519 -N ''' -f /root/key")
        out = client.fail(ssh(ticket, "true") + " 2>&1")
        assert "Permission denied" in out, out
  '';
}
