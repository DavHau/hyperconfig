# ../ipv4-forward.nix with a container slot behind it (hyperhermes'
# nixosModules.container-slots), set up as on som: `gateway` runs the real
# gateway role on 38.89.142.76 (sgp), `som` the backend role with one
# isolated slot that takes a port of the public IPv4 and sends its own
# connections out an egress link (the stand-in for wg-mullvad), and `client`
# plays the internet on vlan 1 and the egress relay on vlan 2, which accepts
# only the tunnel's own source address, as a relay does. Covered: a
# connection to the public IPv4 reaches the slot with the client's address
# and its replies go back through wg-v4fwd (the return mark), not out the
# uplink, where the client would never match them; the slot's own
# connections still leave through the egress link; the return mark leaves
# the Mullvad app's mark alone; a client that only listens (a sleeping
# phone) keeps its connection over a planned restart and a power cut of the
# gateway: what som sends or closes afterwards reaches it, while som still
# opens no connection of its own through the gateway.
{
  pkgs,
  hyperhermes,
}:
let
  inherit (pkgs) lib;

  # Test-only keys; ./vars holds their public halves.
  wgKeys = {
    sgp = "UGJQE4KIqVRoTnfJ4X6YiJNvMt1Vcock2T3t+Vu2vkg=";
    som = "iI9wf7ORSTshbaYsdF62m0yhoi3wRA7v8CpAIWaRxHk=";
  };

  publicIPv4 = "38.89.142.76";
  clientIPv4 = "38.89.142.10";
  somIPv4 = "38.89.142.2";
  # the egress link (wg-mullvad on som): som's end, the relay's end
  tunnelIPv4 = "10.64.0.2";
  relayIPv4 = "10.64.0.1";
  egressTable = 51830;
  # the slot: isolated, one port of the public IPv4
  slotId = 4;
  slotIPv4 = "10.43.${toString slotId}.2";
  slotPort = 14043;

  # What clan provides to ../ipv4-forward.nix: the generator declarations
  # (ignored here), each file's deployed path, and the repo directory the
  # peer's public key is read from.
  clanStub =
    { lib, ... }:
    {
      options.clan.core.settings.directory = lib.mkOption { type = lib.types.path; };
      options.clan.core.vars.generators = lib.mkOption {
        type = lib.types.attrsOf (
          lib.types.submodule (
            { name, ... }:
            let
              generator = name;
            in
            {
              freeformType = lib.types.attrsOf lib.types.anything;
              options.files = lib.mkOption {
                default = { };
                type = lib.types.attrsOf (
                  lib.types.submodule (
                    { name, ... }:
                    {
                      freeformType = lib.types.attrsOf lib.types.anything;
                      options.path = lib.mkOption {
                        type = lib.types.str;
                        default = "/etc/test-vars/${generator}/${name}";
                      };
                    }
                  )
                );
              };
            }
          )
        );
      };
      config.clan.core.settings.directory = ./.;
    };

  wgNode = machine: {
    imports = [
      clanStub
      ../ipv4-forward.nix
    ];
    environment.etc."test-vars/ipv4-forward-wg/privateKey" = {
      text = wgKeys.${machine};
      mode = "0640";
      group = "systemd-network";
    };
    networking.useNetworkd = true;
    networking.useDHCP = false;
    systemd.network.wait-online.enable = false;
  };

  # Answers one HTTP request with its tag and the peer it saw (socat sets
  # SOCAT_PEERADDR).
  responder = pkgs.writeShellScript "responder" ''
    while IFS= read -r line; do
      line=''${line%$'\r'}
      [ -z "$line" ] && break
    done
    printf 'HTTP/1.0 200 OK\r\nContent-Type: text/plain\r\n\r\n%s peer=%s\n' "$1" "$SOCAT_PEERADDR"
  '';

  # `nix-env -p <profile> --set <path>` as symlinks: <profile>-<n>-link to
  # the path, <profile> to the newest link (see som's nix.package).
  profileSet = pkgs.writeShellScript "nix-env" ''
    if [ "$#" -ne 4 ] || [ "$1" != -p ] || [ "$3" != --set ]; then
      echo "nix-env stand-in: only -p <profile> --set <path>" >&2
      exit 1
    fi
    p=$2
    n=1
    while [ -e "$p-$n-link" ] || [ -L "$p-$n-link" ]; do n=$((n + 1)); done
    ${pkgs.coreutils}/bin/ln -s "$4" "$p-$n-link"
    ${pkgs.coreutils}/bin/ln -sfn "$(${pkgs.coreutils}/bin/basename "$p")-$n-link" "$p"
  '';

  # Long-lived connections: `held serve <port>` keeps every connection under
  # the name its client sends first and obeys files in /run/held:
  # <name>.send, <name>.close (FIN), <name>.reset (RST), <name>.read (prints
  # what the client sent meanwhile).
  # `held listen <name> <host> <port>` sends that name and then nothing until
  # /run/say-<name> exists, and prints what arrives.
  # `held stray <source> <port> <target> <port> <ack|syn>` sends one packet of
  # a connection nobody knows.
  holdPort = 14100;
  held = pkgs.writers.writePython3Bin "held" { doCheck = false; } ''
    import os
    import socket
    import struct
    import sys
    import threading
    import time


    def serve(port):
        os.makedirs("/run/held", exist_ok=True)
        conns = {}

        def accept(listener):
            while True:
                c, _ = listener.accept()
                conns[c.recv(100).decode().strip()] = c

        listener = socket.create_server(("0.0.0.0", port))
        threading.Thread(target=accept, args=(listener,), daemon=True).start()
        while True:
            for f in os.listdir("/run/held"):
                name, what = f.rsplit(".", 1)
                c = conns[name]
                if what == "send":
                    c.sendall(b"hello\n")
                elif what == "read":
                    c.settimeout(20)
                    print(name, c.recv(100).decode().strip(), flush=True)
                else:
                    if what == "reset":
                        c.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
                    c.close()
                os.unlink("/run/held/" + f)
            time.sleep(0.1)


    def listen(name, host, port):
        c = socket.create_connection((host, port), timeout=10)
        c.settimeout(None)
        c.sendall(name.encode() + b"\n")
        print("open", flush=True)

        def say():
            while not os.path.exists(f"/run/say-{name}"):
                time.sleep(0.1)
            c.sendall(b"anybody there?\n")

        threading.Thread(target=say, daemon=True).start()
        try:
            while data := c.recv(100):
                print("got", data.decode().strip(), flush=True)
            print("closed", flush=True)
        except ConnectionResetError:
            print("reset", flush=True)


    def checksum(b):
        n = sum(struct.unpack(f"!{len(b) // 2}H", b))
        n = (n >> 16) + (n & 0xFFFF)
        return ~(n + (n >> 16)) & 0xFFFF


    def stray(source, sport, target, dport, flag):
        addresses = socket.inet_aton(source) + socket.inet_aton(target)
        tcp = struct.pack("!HHIIBBHHH", int(sport), int(dport), 1, 1, 5 << 4, {"ack": 0x10, "syn": 2}[flag], 1000, 0, 0)
        check = checksum(addresses + struct.pack("!HH", 6, len(tcp)) + tcp)
        tcp = tcp[:16] + struct.pack("!H", check) + tcp[18:]
        s = socket.socket(socket.AF_INET, socket.SOCK_RAW, socket.IPPROTO_TCP)
        s.bind((source, 0))
        s.sendto(tcp, (target, 0))


    if sys.argv[1] == "serve":
        serve(int(sys.argv[2]))
    elif sys.argv[1] == "listen":
        listen(sys.argv[2], sys.argv[3], int(sys.argv[4]))
    else:
        stray(*sys.argv[2:])
  '';
in
pkgs.testers.runNixOSTest {
  name = "ipv4-forward-slots";
  globalTimeout = 1500;

  nodes.client = {
    virtualisation.vlans = [
      1
      2
    ];
    networking.interfaces.eth1.ipv4.addresses = lib.mkForce [
      {
        address = clientIPv4;
        prefixLength = 24;
      }
      # behind the gateway as well, on a private network of its own
      {
        address = "192.168.77.2";
        prefixLength = 24;
      }
    ];
    networking.interfaces.eth2.ipv4.addresses = lib.mkForce [
      {
        address = relayIPv4;
        prefixLength = 24;
      }
    ];
    networking.firewall.enable = false;
    # The relay end: only the tunnel's own address gets in, so anything som
    # sends down the tunnel unmasqueraded is lost, as it would be at Mullvad.
    networking.nftables.enable = true;
    networking.nftables.tables.relay = {
      family = "inet";
      content = ''
        chain input {
          type filter hook input priority filter; policy accept;
          iifname "eth2" ip saddr != ${tunnelIPv4} drop
          tcp sport 14999 tcp flags & (syn | ack) == syn counter name stray_syn
          udp dport 14998 counter name stray_udp
          tcp sport 14999 ip daddr ${clientIPv4} counter name stray_public
          tcp sport 14999 ip daddr 192.168.77.2 counter name stray_private
        }
        # stands in for a target that plays along: no RST for a stray ACK
        chain output {
          type filter hook output priority filter; policy accept;
          tcp sport 14998 tcp flags & rst == rst drop
        }
        counter stray_syn { }
        counter stray_udp { }
        counter stray_public { }
        counter stray_private { }
      '';
    };
    # tells each caller the address it came from
    systemd.services.peer4 = {
      wantedBy = [ "multi-user.target" ];
      serviceConfig.ExecStart = "${pkgs.socat}/bin/socat TCP4-LISTEN:8081,fork,reuseaddr EXEC:'${responder} client'";
    };
    # a mail server's place
    systemd.services.peer25 = {
      wantedBy = [ "multi-user.target" ];
      serviceConfig.ExecStart = "${pkgs.socat}/bin/socat TCP4-LISTEN:25,fork,reuseaddr EXEC:'${responder} client'";
    };
    environment.systemPackages = [
      pkgs.curl
      held
    ];
  };

  nodes.gateway = {
    imports = [ (wgNode "sgp") ];
    hyper.ipv4Forward.role = "gateway";
    # as on sgp
    hyper.ipv4Forward.outboundTcpPorts = [ 25 ];
    networking.interfaces.eth1.ipv4.addresses = lib.mkForce [
      {
        address = publicIPv4;
        prefixLength = 24;
      }
      {
        address = "192.168.77.1";
        prefixLength = 24;
      }
    ];
  };

  nodes.som =
    { config, ... }:
    {
      imports = [
        (wgNode "som")
        hyperhermes.nixosModules.container-slots
      ];
      virtualisation.memorySize = 2048;
      virtualisation.cores = 2;
      virtualisation.vlans = [
        1
        2
      ];

      hyper.ipv4Forward.role = "backend";
      networking.firewall.interfaces.wg-v4fwd.allowedTCPPorts = [ holdPort ];
      systemd.services.held = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = "${held}/bin/held serve ${toString holdPort}";
      };

      # The egress link, as ../mullvad-egress/egress.nix sets up wg-mullvad:
      # its own table with a default route, loose reverse-path checks.
      networking.interfaces.eth2.ipv4.addresses = lib.mkForce [
        {
          address = tunnelIPv4;
          prefixLength = 24;
        }
      ];
      systemd.network.networks."40-eth2".routes = [
        {
          Gateway = relayIPv4;
          Table = egressTable;
        }
      ];
      boot.kernel.sysctl."net.ipv4.conf.eth2.rp_filter" = 2;
      networking.firewall.extraReversePathFilterRules = ''
        iifname "eth2" accept
      '';
      # As on som (../vpn.nix): isolatedEgress needs a loose rpfilter.
      networking.firewall.checkReversePath = "loose";

      # nspawn idmaps /nix/store into a slot with its own user namespace;
      # neither the host's virtiofs share nor the writable overlay on it
      # allows that, a read-only store image (erofs) does (on som: zfs).
      virtualisation.useNixStoreImage = true;
      virtualisation.writableStore = false;
      # nix cannot open that store at all (LocalStore creates
      # /nix/store/.links even in read-only mode), so the seed's
      # `nix-env -p <profile> --set <system>` gets a stand-in that writes
      # the same generation symlinks; on som the real one runs.
      nix.package = pkgs.symlinkJoin {
        inherit (pkgs.nix) pname version;
        passthru = pkgs.nix.passthru;
        paths = [ pkgs.nix ];
        postBuild = ''
          rm $out/bin/nix-env
          cp ${profileSet} $out/bin/nix-env
        '';
      };
      # nspawn binds the db into every slot; nothing here ever opens it.
      systemd.tmpfiles.rules = [ "d /nix/var/nix/db 0755 root root -" ];

      # The uplink becomes a port of br0, which carries the address. It is
      # on-link with the client: a reply that left this way would reach the
      # client from the tunnel address, which it never talked to.
      networking.interfaces.eth1.ipv4.addresses = lib.mkForce [ ];
      networking.interfaces.eth1.ipv6.addresses = lib.mkForce [ ];
      systemd.network.networks."40-br0".address = [ "${somIPv4}/24" ];
      services.container-slots = {
        enable = true;
        uplink = "eth1";
        # the test driver's MAC for this node on vlan 1
        uplinkMac = "52:54:00:12:01:${
          lib.fixedWidthString 2 "0" (lib.toHexString config.virtualisation.test.nodeNumber)
        }";
        # som's home LAN, absent here
        lanIPv4 = "192.168.8.0/24";
        ipv6Prefix = "2001:db8:1:2";
        deployKeys = [ ];
        # as on som (machines/som/container-slots.nix)
        foreignMarks.ipv4-forward = config.hyper.ipv4Forward.returnMark;
        publicIPv4Interface = "wg-v4fwd";
        isolatedEgress = {
          interface = "eth2";
          table = egressTable;
        };
        slots.web = {
          id = slotId;
          mode = "isolated";
          publicIPv4Ports = [
            slotPort
            (slotPort + 1)
          ];
        };
      };

      environment.systemPackages = [
        pkgs.curl
        pkgs.netcat-openbsd
        held
      ];
    };

  testScript =
    { nodes, ... }:
    let
      returnMark = nodes.som.hyper.ipv4Forward.returnMark;
      mark = toString returnMark;
      markHex = "0x${lib.toLower (lib.toHexString returnMark)}";
    in
    ''
      in_slot = "${pkgs.util-linux}/bin/nsenter -t $(machinectl show web -p Leader --value) -a "
      public = "http://${publicIPv4}:${toString slotPort}/"

      start_all()
      som.wait_for_unit("container@web.service")
      client.wait_for_unit("peer4.service")
      som.wait_until_succeeds("ping -c1 -W1 10.99.0.1", timeout=60)
      # the guest's firewall is the guest's business: open it
      som.succeed(in_slot + "-n ${pkgs.nftables}/bin/nft flush ruleset")
      som.succeed(f"systemd-run --unit=web-port {in_slot}${pkgs.socat}/bin/socat TCP-LISTEN:${toString slotPort},fork,reuseaddr EXEC:'${responder} web'")
      som.wait_until_succeeds("nc -z -w 5 ${slotIPv4} ${toString slotPort}", timeout=30)

      with subtest("the public IPv4 reaches the slot and answers through the tunnel"):
          client.wait_until_succeeds(f"curl -s -m 10 {public} | grep -qx 'web peer=${clientIPv4}'", timeout=60)
          # the slot's replies carry the return mark, which routes them into
          # the tunnel's table
          out = som.succeed("ip route get ${clientIPv4} from ${slotIPv4} iif ve-web mark ${mark}")
          assert "dev wg-v4fwd" in out, out
          # without the mark rule they leave over br0 and never match
          som.succeed("ip rule del priority 101")
          client.fail(f"curl -s -m 5 {public}")
          som.succeed("ip rule add fwmark ${mark}/${mark} lookup 51820 priority 101")
          client.succeed(f"curl -s -m 10 {public} | grep -qx 'web peer=${clientIPv4}'")

      with subtest("the slot's own connections leave through the egress link"):
          out = som.succeed(in_slot + "${pkgs.curl}/bin/curl -s -m 5 http://${clientIPv4}:8081/")
          assert out.strip() == "client peer=${tunnelIPv4}", out
          out = som.succeed("ip route get ${clientIPv4} from ${slotIPv4} iif ve-web mark 0x2000000")
          assert "dev eth2" in out, out

      with subtest("the return mark leaves the Mullvad app's mark alone"):
          som.succeed("ip rule | grep -q 'fwmark ${markHex}/${markHex} lookup 51820'")
          out = som.succeed("ip route get ${clientIPv4} mark 0x6d6f6c65")
          assert "wg-v4fwd" not in out, out

      # The slot's own listener, next to som's: another way back (the mark).
      som.succeed(f"systemd-run --unit=web-held {in_slot}${held}/bin/held serve ${toString (slotPort + 1)}")
      targets = {"som": (${toString holdPort}, ""), "slot": (${toString (slotPort + 1)}, in_slot)}

      def said(name, what, timeout):
          client.wait_until_succeeds(f"journalctl -u {name} -o cat | grep -qx '{what}'", timeout=timeout)

      def tell(where, name, what):
          som.succeed(f"{targets[where][1]}${pkgs.coreutils}/bin/touch /run/held/{name}.{what}")

      def outage(how, stop):
          cases = ["quiet", "during", "closed", "speaks", "close", "reset"]
          for where, (port, _) in targets.items():
              for case in cases:
                  name = f"{how}-{where}-{case}"
                  client.wait_until_succeeds(f"${pkgs.netcat-openbsd}/bin/nc -z -w 2 ${publicIPv4} {port}", timeout=60)
                  client.succeed(f"systemd-run --unit={name} ${held}/bin/held listen {name} ${publicIPv4} {port}")
                  said(name, "open", 20)
          stop()
          for where in targets:
              tell(where, f"{how}-{where}-during", "send")
              tell(where, f"{how}-{where}-closed", "close")
          gateway.start()
          gateway.wait_for_unit("multi-user.target")
          som.wait_until_succeeds("ping -c1 -W1 10.99.0.1", timeout=90)
          for where in targets:
              name = f"{how}-{where}"
              with subtest(f"{how}, {where}: what is sent after it reaches a client that only listens"):
                  tell(where, f"{name}-quiet", "send")
                  said(f"{name}-quiet", "got hello", 20)
              with subtest(f"{how}, {where}: what was sent during it arrives"):
                  said(f"{name}-during", "got hello", 90)
              with subtest(f"{how}, {where}: a connection closed during it is closed for the client"):
                  said(f"{name}-closed", "closed", 90)
              with subtest(f"{how}, {where}: what the client sends after it arrives"):
                  client.succeed(f"touch /run/say-{name}-speaks")
                  tell(where, f"{name}-speaks", "read")
                  som.wait_until_succeeds(f"journalctl -o cat | grep -qx '{name}-speaks anybody there?'", timeout=25)
              with subtest(f"{how}, {where}: a connection closed after it is closed for the client"):
                  tell(where, f"{name}-close", "close")
                  said(f"{name}-close", "closed", 20)
              with subtest(f"{how}, {where}: a connection reset after it is reset for the client"):
                  tell(where, f"{name}-reset", "reset")
                  said(f"{name}-reset", "reset", 20)

      outage("restart", gateway.shutdown)
      outage("powercut", gateway.crash)

      def strays(kind):
          return int(client.succeed(f"nft list counter inet relay stray_{kind} | grep -oP 'packets \\K[0-9]+'"))

      def stray(node, args):
          node.succeed(f"held stray {args}")

      def arrives(kind, count):
          client.wait_until_succeeds(f"nft list counter inet relay stray_{kind} | grep -q 'packets {count} '", timeout=10)

      ack = "10.99.0.2 14999 ${clientIPv4} 14998 ack"
      with subtest("som's mail leaves as the public address, no other connection of its own does"):
          out = som.succeed("curl -s -m 5 --interface 10.99.0.2 http://${clientIPv4}:25/")
          assert out.strip() == "client peer=${publicIPv4}", out
          client.succeed("curl -s -m 5 http://${clientIPv4}:8081/")
          som.fail("curl -s -m 5 --interface 10.99.0.2 http://${clientIPv4}:8081/")

      with subtest("no private network, no UDP"):
          stray(som, "10.99.0.2 14999 192.168.77.2 14998 ack")
          som.succeed("echo x | nc -u -w 1 -s 10.99.0.2 ${clientIPv4} 14998")
          # sent later and there: the two before it were dropped, not late
          stray(som, ack)
          arrives("public", 1)
          assert (strays("private"), strays("udp")) == (0, 0)

      with subtest("no SYN either on a connection the other end has answered"):
          # som's kernel would answer with a RST, which ends the entry
          som.succeed("nft 'add table ip quiet; add chain ip quiet output { type filter hook output priority 0; }; add rule ip quiet output tcp sport 14999 tcp flags & rst == rst drop'")
          stray(som, ack)
          stray(client, "${clientIPv4} 14998 ${publicIPv4} 14999 ack")
          gateway.wait_until_succeeds("grep 'sport=14999 dport=14998' /proc/net/nf_conntrack | grep -qv UNREPLIED", timeout=10)
          stray(som, "10.99.0.2 14999 ${clientIPv4} 14998 syn")
          before = strays("public")
          stray(som, ack)
          client.wait_until_succeeds(f"test $(nft list counter inet relay stray_public | grep -oP 'packets \\K[0-9]+') -gt {before}", timeout=10)
          assert strays("syn") == 0
    '';
}
