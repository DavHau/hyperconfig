# ./portforward.nix and the per-tunnel resolver (./dns.nix `resolver`)
# against a fake provider: container `proton` is the WireGuard server
# (10.2.0.1 inside the tunnel), "the internet" (nginx on 203.0.113.10
# answering with the client address it saw: 10.2.0.2 = through the tunnel,
# 192.168.1.1 = over the uplink), the in-tunnel resolver (unbound on
# 10.2.0.1: marker = 203.0.113.53; over the uplink 192.168.1.2 it says
# 198.51.100.53) and a NAT-PMP responder (python, port from
# /tmp/natpmp-port, like ProtonVPN: one port for UDP and TCP whatever was
# asked; refusing the next N requests when told to, like a provider not
# ready yet right after the tunnel came up). The client's `seeder` unit (a tunnel user) listens on the
# forwarded port it reads at start; the port forwarder must publish the
# port, open exactly it on wg-proton and restart the seeder when it changes.
# Failover and fallback (./failover.sh): `proton2` is a second server of the
# same provider (same client key, as Proton's keys are account-wide; its
# NAT-PMP hands out 43000), `relaymv` a Mullvad relay of the `crawler`
# tunnel, proton's `fallback`. When proton stops answering the tunnel moves
# to proton2 and the port follows; when no server answers its users leave
# through relaymv (still a tunnel, never the uplink, no inbound port) and
# come back once a server answers. proton2 can be told to reset every
# connection for a few seconds from the client's first one on (`warmup`,
# as Proton servers do after a new session): the failover's probe must
# ride it out.
{ pkgs }:
let
  marker = "marker.example.net";
  # Test-only keys.
  clientKey = pkgs.writeText "client.key" "oDo351gr0UPzU4ex3TzYbnJCvCDP5TGQMxnLUsPr0mo=";
  clientPub = "cPO7htK35VbRGFJsVIomGX9hau09HpGGgNdv7SBbKTw=";
  serverKey = pkgs.writeText "server.key" "EJI6HBbdnope4OYeIWH24MLGfOYkxPe9cRzaZHmG40E=";
  serverPub = "brG6NaMb5h/iC8RwTcGQ7sXKr6kL9N0gaPUOnrZisgI=";
  portFile = "/run/mullvad-egress-proton-portforward/port";
  # Test-only keys: the Mullvad relay and the client's Mullvad device.
  mvServerKey = pkgs.writeText "mv-server.key" "0NNDul0wXsScFs28i/TQtLOr2QQ0GYMSJj2H2l8VjVA=";
  mvServerPub = "W/+ZP9ilxhgHiIneUnSAW0yKNBGO9CC3w2bCnBJZWQg=";
  mvClientKey = pkgs.writeText "mv-client.key" "kF89UJQh0XMhaMqDz2SjpONrXNQpeV7e/nhRcHA+13o=";
  mvClientPub = "5fb+F2hZ/qFYfhW6xQNpSxwtblE4rZybEiADI2PQgGE=";
  proton2Key = pkgs.writeText "proton2.key" "GIgOJ+DpIhDKjudjHzwUCHBjkeDhJPu0S3mUZwFpwko=";
  proton2Pub = "/r/9t1Tlj9mf9hoQ0cMXMHv7a/KsqtDjxSB3RE3cMwk=";
  # node numbers follow the sorted names: client .1, proton .2 (also the
  # client's gateway), proton2 .3, relaymv .4
  proton2Endpoint = "192.168.1.3:51820";
  # the client's tunnel IPv6 address, as Proton's (/128 on the server)
  clientV6 = "2a07:b944::2:2/128";
  # the probes: "the internet" of each server, both families
  probe4 = "http://203.0.113.10/";
  probe6 = "http://[2001:db8:ff::10]/";
  mvEndpoint = "192.168.1.4:51820";

  # another WireGuard server: "the internet" (203.0.113.10 says `tag` and
  # the client address it saw) and a resolver (marker -> `dnsAnswer`)
  # inside the tunnel at `gateway`
  server =
    {
      key,
      peer,
      peerIp,
      peerIps6 ? [ ],
      gateway,
      tag,
      dnsAnswer,
    }:
    {
      networking.firewall.enable = false;
      networking.wireguard.interfaces.wg0 = {
        ips = [
          "${gateway}/32"
          "203.0.113.10/32"
          "2001:db8:ff::10/128"
        ];
        listenPort = 51820;
        privateKeyFile = "${key}";
        peers = [
          {
            publicKey = peer;
            allowedIPs = [ "${peerIp}/32" ] ++ peerIps6;
          }
        ];
      };
      services.nginx = {
        enable = true;
        virtualHosts.whoami = {
          default = true;
          locations."/".return = ''200 "${tag} $remote_addr\n"'';
        };
      };
      services.unbound = {
        enable = true;
        resolveLocalQueries = false;
        enableRootTrustAnchor = false;
        settings.server = {
          interface = [ gateway ];
          ip-freebind = true;
          access-control = [ "0.0.0.0/0 allow" ];
          local-zone = ''"${marker}." static'';
          local-data = ''"${marker}. A ${dnsAnswer}"'';
        };
      };
      environment.systemPackages = [
        pkgs.netcat
        pkgs.wireguard-tools
      ];
    };

  natpmpd = pkgs.writeText "natpmpd.py" ''
    import socket, struct, time
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.setsockopt(socket.SOL_IP, 15, 1)  # IP_FREEBIND: wg0 may come later
    s.bind(("10.2.0.1", 5351))
    start = time.time()
    while True:
        d, a = s.recvfrom(64)
        if len(d) < 2 or d[0] != 0:
            continue
        op = d[1]
        epoch = int(time.time() - start)
        # like a provider not ready yet (a tunnel just up): refuse the
        # next N requests (count in /tmp/natpmp-refuse) with result 3
        try:
            refuse = int(open("/tmp/natpmp-refuse").read())
        except (OSError, ValueError):
            refuse = 0
        if refuse > 0:
            open("/tmp/natpmp-refuse", "w").write(str(refuse - 1))
            with open("/tmp/natpmp.log", "a") as f:
                f.write(f"{a[0]} op={op} refused\n")
            s.sendto(struct.pack("!BBHI", 0, 128 + op, 3, epoch), a)
            continue
        if op == 0:
            # natpmpc refuses a reserved "public" address (TEST-NET etc.)
            s.sendto(struct.pack("!BBHI4s", 0, 128, 0, epoch, socket.inet_aton("74.63.204.213")), a)
        elif op in (1, 2) and len(d) >= 12:
            internal, _, life = struct.unpack("!HHI", d[4:12])
            port = int(open("/tmp/natpmp-port").read())
            with open("/tmp/natpmp.log", "a") as f:
                f.write(f"{a[0]} op={op} internal={internal} life={life} -> {port}\n")
            s.sendto(struct.pack("!BBHIHHI", 0, 128 + op, 0, epoch, internal, port, min(life, 60)), a)
  '';

  # like a ProtonVPN server right after a new session (som, 2026-12-20):
  # TCP to "the internet" is reset from the client's first connection on
  # for `$1` more seconds (Proton closed every TLS session for ~4 s after
  # a new handshake), then passes. Armed before the switch (no client
  # traffic reaches this server before it); logs how many it reset.
  warmup = pkgs.writeShellScript "warmup" ''
    set -eu
    export PATH=${
      pkgs.lib.makeBinPath [
        pkgs.nftables
        pkgs.coreutils
        pkgs.gawk
      ]
    }
    resets() { nft list chain inet warmup input | awk '{ for (i = 1; i < NF; i++) if ($i == "packets") print $(i + 1) }'; }
    nft -f - <<'EOF'
    table inet warmup {
      chain input {
        type filter hook input priority 0; policy accept;
        iifname "wg0" tcp dport 80 counter reject with tcp reset
      }
    }
    EOF
    echo "armed" >/tmp/warmup.log
    until [ "$(resets)" -gt 0 ]; do sleep 0.2; done
    echo "warming up from $(date +%s.%N)" >>/tmp/warmup.log
    for _ in $(seq "$1"); do sleep 1; done
    echo "reset packets $(resets)" >>/tmp/warmup.log
    nft delete table inet warmup
    echo "warm from $(date +%s.%N)" >>/tmp/warmup.log
  '';

  # tcp + udp on the forwarded port; answers "seeder"
  seeder = pkgs.writeText "seeder.py" ''
    import os, socket, threading, time
    # like Webtor: runs without a forwarded port, restarted with one
    if not os.path.exists("${portFile}"):
        while True:
            time.sleep(3600)
    port = int(open("${portFile}").read())
    def tcp():
        t = socket.socket(); t.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        t.bind(("0.0.0.0", port)); t.listen()
        while True:
            c, _ = t.accept(); c.sendall(b"seeder\n"); c.close()
    threading.Thread(target=tcp, daemon=True).start()
    u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); u.bind(("0.0.0.0", port))
    while True:
        _, a = u.recvfrom(100); u.sendto(b"seeder\n", a)
  '';
in
pkgs.testers.runNixOSTest {
  name = "mullvad-egress-portforward";
  globalTimeout = 900;

  containers.proton = {
    networking.firewall.enable = false;
    networking.wireguard.interfaces.wg0 = {
      ips = [
        "10.2.0.1/32"
        "203.0.113.10/32"
        "192.0.2.2/32"
        "2001:db8:ff::10/128"
      ];
      listenPort = 51820;
      privateKeyFile = "${serverKey}";
      peers = [
        {
          publicKey = clientPub;
          allowedIPs = [
            "10.2.0.2/32"
            clientV6
          ];
        }
      ];
    };
    services.nginx = {
      enable = true;
      virtualHosts.whoami = {
        default = true;
        locations."/".return = ''200 "$remote_addr\n"'';
      };
    };
    services.unbound = {
      enable = true;
      resolveLocalQueries = false;
      enableRootTrustAnchor = false;
      settings = {
        server = {
          interface = [
            "10.2.0.1"
            "192.168.1.2"
          ];
          ip-freebind = true;
          access-control = [ "0.0.0.0/0 allow" ];
          access-control-view = [
            "10.2.0.0/16 tunnel"
            "192.168.1.0/24 uplink"
          ];
        };
        view =
          map
            (v: {
              inherit (v) name;
              local-zone = ''"${marker}." static'';
              local-data = ''"${marker}. A ${v.addr}"'';
            })
            [
              {
                name = "tunnel";
                addr = "203.0.113.53";
              }
              {
                name = "uplink";
                addr = "198.51.100.53";
              }
            ];
      };
    };
    systemd.services.natpmpd = {
      wantedBy = [ "multi-user.target" ];
      preStart = "echo 40000 > /tmp/natpmp-port";
      serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 ${natpmpd}";
    };
    environment.systemPackages = [
      pkgs.socat
      pkgs.netcat
    ];
  };

  containers.proton2 = {
    imports = [
      (server {
        key = proton2Key;
        peer = clientPub;
        peerIp = "10.2.0.2";
        peerIps6 = [ clientV6 ];
        gateway = "10.2.0.1";
        tag = "proton2";
        dnsAnswer = "203.0.113.52";
      })
    ];
    systemd.services.natpmpd = {
      wantedBy = [ "multi-user.target" ];
      preStart = "echo 43000 > /tmp/natpmp-port";
      serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 ${natpmpd}";
    };
  };

  containers.relaymv = {
    imports = [
      (server {
        key = mvServerKey;
        peer = mvClientPub;
        peerIp = "10.64.0.3";
        gateway = "10.64.0.1";
        tag = "mullvad";
        dnsAnswer = "203.0.113.64";
      })
    ];
  };

  containers.client =
    { lib, pkgs, ... }:
    {
      imports = [
        ./egress.nix
        ./dns.nix
        ./portforward.nix
      ];
      networking.useNetworkd = true;
      networking.nftables.enable = true;
      networking.firewall.enable = true;
      networking.defaultGateway = {
        address = "192.168.1.2";
        interface = "eth1";
      };
      boot.kernel.sysctl."net.ipv4.conf.all.rp_filter" = 1;
      services.resolved.enable = true;
      networking.useHostResolvConf = false;
      networking.nameservers = [ "192.168.1.2" ];

      users.users.protonvpn = {
        isSystemUser = true;
        uid = 1230;
        group = "protonvpn";
      };
      users.groups.protonvpn = { };
      users.users.torrent = {
        isNormalUser = true;
        uid = 1240;
      };
      systemd.services.seeder = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          User = "torrent";
          ExecStart = "${pkgs.python3}/bin/python3 ${seeder}";
        };
      };
      # another listener of the same user, on a port nobody forwards
      systemd.services.other = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          User = "torrent";
          ExecStart = "${pkgs.socat}/bin/socat TCP-LISTEN:9999,fork,reuseaddr SYSTEM:'echo other'";
        };
      };

      hyper.mullvadEgress = {
        # the default tunnel stays unregistered (no addresses): no link
        relays = [
          {
            endpoint = "192.0.2.9:51820";
            publicKey = serverPub;
          }
        ];
        dns.services = [
          "seeder"
          "other"
        ];
        tunnels.proton = {
          interface = "wg-proton";
          table = 51832;
          privateKeyFile = "${clientKey}";
          addresses = [
            "10.2.0.2/32"
            clientV6
          ];
          probe = {
            ipv4 = [ probe4 ];
            ipv6 = [ probe6 ];
          };
          relays = [
            {
              endpoint = "192.0.2.2:51820";
              publicKey = serverPub;
            }
            {
              endpoint = proton2Endpoint;
              publicKey = proton2Pub;
            }
          ];
          fallback = "crawler";
          users = [
            "protonvpn"
            "torrent"
          ];
          gateways = [ "10.2.0.1" ];
          resolver = {
            address = "127.0.0.154";
            user = "protonvpn";
          };
          # som's shape (Webtor): restarted on an exit change and on a new
          # port; a move between servers leaves it to the port forwarder
          restartOnExitChange = [ "seeder" ];
          portForward = {
            enable = true;
            gateway = "10.2.0.1";
            user = "protonvpn";
            restartUnits = [ "seeder" ];
          };
        };
        # only proton's fallback: no users of its own
        tunnels.crawler = {
          interface = "wg-mv-crawler";
          table = 51831;
          privateKeyFile = "${mvClientKey}";
          addresses = [ "10.64.0.3/32" ];
          relays = [
            {
              endpoint = mvEndpoint;
              publicKey = mvServerPub;
            }
          ];
        };
      };
      # the test runs the rounds itself
      systemd.timers.mullvad-egress-proton-portforward.enable = false;
      systemd.timers.mullvad-egress-proton-rules-check.enable = false;
      systemd.timers.mullvad-egress-proton-failover.enable = false;
      systemd.timers.mullvad-egress-crawler-rules-check.enable = false;

      environment.systemPackages = [
        pkgs.curl
        pkgs.dig
        pkgs.wireguard-tools
        pkgs.nftables
      ];
    };

  testScript = ''
    def as_torrent(cmd):
        return client.execute(f"runuser -u torrent -- {cmd}")

    def pf_round():
        rc, out = client.execute("systemctl start mullvad-egress-proton-portforward.service")
        if rc != 0:
            print(client.execute("journalctl -u mullvad-egress-proton-portforward --no-pager -o cat | tail -n 30")[1])
            raise AssertionError("port forward round failed")

    start_all()
    proton.wait_for_unit("wireguard-wg0.service", timeout=120)
    proton.wait_for_unit("natpmpd.service", timeout=120)
    proton.wait_for_unit("unbound.service", timeout=120)
    proton.wait_for_unit("nginx.service", timeout=120)
    for m in (proton2, relaymv):
        m.wait_for_unit("wireguard-wg0.service", timeout=120)
        m.wait_for_unit("nginx.service", timeout=120)
        m.wait_for_unit("unbound.service", timeout=120)
    proton2.wait_for_unit("natpmpd.service", timeout=120)
    client.wait_until_succeeds("ip route show table 51832 | grep -q 'default dev wg-proton'", timeout=90)
    client.wait_until_succeeds("ss -lnu | grep -q '127.0.0.154:53 '", timeout=60)

    with subtest("the tunnel user leaves through wg-proton"):
        client.wait_until_succeeds("runuser -u torrent -- curl -sS --max-time 3 http://203.0.113.10/ | grep -qx 10.2.0.2", timeout=60)
        # root (not a tunnel user) keeps the uplink
        assert client.succeed("curl -sS --max-time 3 http://203.0.113.10/").strip() == "192.168.1.1"

    with subtest("DNS: the tunnel's own resolver, and only that"):
        assert as_torrent("dig +short +time=3 +tries=1 @127.0.0.154 ${marker}")[1].strip() == "203.0.113.53"
        rc, out = as_torrent("dig +short +time=2 +tries=1 @127.0.0.53 ${marker}")
        assert rc != 0 or out.strip() == "", f"resolved's stub answered the tunnel user: {out}"
        rc, out = as_torrent("dig +short +time=2 +tries=1 @192.168.1.2 ${marker}")
        assert rc != 0 or out.strip() == "", f"the uplink resolver answered: {out}"
        # a dns.services unit's resolv.conf names the tunnel's resolver
        pid = client.succeed("systemctl show -p MainPID --value other.service").strip()
        client.succeed(f"nsenter -t {pid} -m -- grep -qx 'nameserver 127.0.0.154' /etc/resolv.conf")

    with subtest("boot: nftables' start pulls in a round that maps the port"):
        client.wait_until_succeeds("test -s ${portFile}", timeout=60)
        assert client.succeed("cat ${portFile}").strip() == "40000"

    with subtest("an emptied set: nothing comes in until a round refills it"):
        client.wait_until_succeeds("ss -ltn | grep -q ':40000 '", timeout=30)
        client.succeed("nft flush set inet mullvad-egress-proton-inbound forwarded")
        proton.fail("nc -z -w 3 10.2.0.2 40000")

    with subtest("a round publishes the port, opens it and the seeder listens on it"):
        pf_round()
        assert client.succeed("cat ${portFile}").strip() == "40000"
        client.succeed("stat -c %a ${portFile} | grep -qx 644")
        mlog = proton.succeed("cat /tmp/natpmp.log")
        assert "10.2.0.2 op=1" in mlog and "10.2.0.2 op=2" in mlog, mlog
        client.succeed("nft list set inet mullvad-egress-proton-inbound forwarded | grep -q 'tcp . 40000'")
        client.wait_until_succeeds("ss -ltn | grep -q ':40000 '", timeout=30)
        proton.wait_until_succeeds("echo | nc -w 3 10.2.0.2 40000 | grep -qx seeder", timeout=30)
        client.succeed("nft list set inet mullvad-egress-proton-inbound forwarded | grep -q 'udp . 40000'")
        out = proton.succeed("echo hi | socat -t 3 - UDP:10.2.0.2:40000,bind=203.0.113.10 || true").strip()
        if "seeder" not in out.split():
            print(client.execute("set -x; ss -lunp; nft list table inet mullvad-egress-proton-inbound; nft list chain inet mullvad-egress-proton tunneled; conntrack -L -p udp 2>&1 | head; journalctl -u seeder --no-pager | tail -n 5; ip route get 203.0.113.10 uid 1240")[1])
            raise AssertionError(f"UDP to the forwarded port: {out!r}")

    with subtest("only the forwarded port reaches in"):
        client.succeed("ss -ltn | grep -q ':9999 '")
        proton.fail("nc -z -w 3 10.2.0.2 9999")
        # over the LAN (not the tunnel) nixos-fw keeps 40000 closed as before
        client.succeed("nft list chain inet nixos-fw input-allow | grep -q 'iifname \"wg-proton\"'")

    with subtest("a ruleset reload empties the set; the reload refills it"):
        client.succeed("systemctl reload nftables.service")
        client.wait_until_succeeds("nft list set inet mullvad-egress-proton-inbound forwarded | grep -q 'tcp . 40000'", timeout=30)
        proton.wait_until_succeeds("echo | nc -w 3 10.2.0.2 40000 | grep -qx seeder", timeout=30)

    with subtest("same port: renewal, no restart"):
        inv = client.succeed("systemctl show -p InvocationID --value seeder.service").strip()
        pf_round()
        assert client.succeed("systemctl show -p InvocationID --value seeder.service").strip() == inv

    with subtest("rekey: the kernel's own handshake after 120 s passes the gates"):
        # (som 2026-12-20: suspected, not the cause; kept as a guard) the
        # first handshake came from `wg set`/networkd, the rekey from the
        # kernel on its own; both must get through, and data with them
        hs0 = int(client.succeed("wg show wg-proton latest-handshakes | cut -f2").strip())
        client.wait_until_succeeds(f"runuser -u torrent -- curl -sS --max-time 3 http://203.0.113.10/ >/dev/null; [ $(wg show wg-proton latest-handshakes | cut -f2) -gt {hs0} ]", timeout=240)
        client.succeed("runuser -u torrent -- curl -sS --max-time 3 http://203.0.113.10/ | grep -qx 10.2.0.2")
        pf_round()

    with subtest("a new port moves the gate and the seeder"):
        proton.succeed("echo 41000 > /tmp/natpmp-port")
        pf_round()
        assert client.succeed("cat ${portFile}").strip() == "41000"
        client.wait_until_succeeds("ss -ltn | grep -q ':41000 '", timeout=30)
        proton.wait_until_succeeds("echo | nc -w 3 10.2.0.2 41000 | grep -qx seeder", timeout=30)
        client.fail("nft list set inet mullvad-egress-proton-inbound forwarded | grep -q 40000")

    with subtest("a provider not ready yet (tunnel just up): the round retries and succeeds"):
        proton.succeed("echo 42000 > /tmp/natpmp-port; echo 8 > /tmp/natpmp-refuse")
        pf_round()
        assert proton.succeed("cat /tmp/natpmp-refuse").strip() == "0"
        assert proton.succeed("grep -c refused /tmp/natpmp.log").strip() == "8"
        assert client.succeed("cat ${portFile}").strip() == "42000"
        client.succeed("journalctl -u mullvad-egress-proton-portforward --no-pager -o cat | grep -q 'mapped after'")
        client.wait_until_succeeds("ss -ltn | grep -q ':42000 '", timeout=30)
        proton.wait_until_succeeds("echo | nc -w 3 10.2.0.2 42000 | grep -qx seeder", timeout=30)

    def failover(**env):
        if "FAILOVER_MAX_AGE" in env:
            # the last handshake must be older than the test's max age
            client.wait_until_succeeds("wg show wg-proton latest-handshakes | awk -v now=$(date +%s) '{ exit !(now - $2 >= 3) }'", timeout=30)
        for k, v in env.items():
            client.succeed(f"systemctl set-environment {k}={v}")
        client.succeed("journalctl --rotate; journalctl --vacuum-time=1s >/dev/null 2>&1 || true")
        since = client.succeed("date '+%Y-%m-%d %H:%M:%S'").strip()
        print(client.succeed("date +%s; wg show wg-proton latest-handshakes; wg show wg-proton endpoints"))
        rc, out = client.execute("systemctl start mullvad-egress-proton-failover.service")
        for k in env:
            client.succeed(f"systemctl unset-environment {k}")
        # the run's lines reach the journal asynchronously: read once its
        # end is in (a 15 s probe run once came back with "Starting" only)
        client.wait_until_succeeds(f"journalctl -u mullvad-egress-proton-failover --since '{since}' --no-pager -o cat | grep -qE '^(Finished|mullvad-egress-proton-failover.service: Failed)'", timeout=15)
        log = client.succeed(f"journalctl -u mullvad-egress-proton-failover --since '{since}' --no-pager -o cat")
        print(log)
        assert rc == 0, f"failover run failed: {log}"
        return log

    def exit_of(cmd="curl -sS --max-time 3 http://203.0.113.10/"):
        rc, out = as_torrent(cmd)
        return out.strip() if rc == 0 else f"rc={rc}"

    with subtest("failover: a dead server moves the tunnel to the next, the port follows"):
        client.wait_until_succeeds("ss -ltn | grep -q ':42000 '", timeout=30)
        # proton stops answering this device (as US-UT#43 did)
        proton.succeed("wg set wg0 peer ${clientPub} remove")
        inv = client.succeed("systemctl show -p InvocationID --value mullvad-egress-proton-dns.service").strip()
        seeder_inv = client.succeed("systemctl show -p InvocationID --value seeder.service").strip()
        failover(FAILOVER_MAX_AGE=1, FAILOVER_WAIT=10)
        client.succeed("wg show wg-proton endpoints | grep -qF '${proton2Endpoint}'")
        # the seeder is the port forwarder's to restart (once, on the new
        # port), not the failover's (it would start on the old port)
        assert client.succeed("systemctl show -p InvocationID --value seeder.service").strip() == seeder_inv
        client.succeed("grep -qxF '${proton2Pub}' /var/lib/mullvad-egress-proton-failover/relay")
        client.fail("test -e /var/lib/mullvad-egress-proton-failover/fallback")
        # the tunnel's own resolver restarted (it marked the dead path down)
        assert client.succeed("systemctl show -p InvocationID --value mullvad-egress-proton-dns.service").strip() != inv
        client.wait_until_succeeds("runuser -u torrent -- curl -sS --max-time 3 http://203.0.113.10/ | grep -qx 'proton2 10.2.0.2'", timeout=30)
        client.wait_until_succeeds("runuser -u torrent -- dig +short +time=3 +tries=1 @127.0.0.154 ${marker} | grep -qx 203.0.113.52", timeout=30)
        pf_round()
        assert client.succeed("cat ${portFile}").strip() == "43000"
        assert client.succeed("systemctl show -p InvocationID --value seeder.service").strip() != seeder_inv
        client.wait_until_succeeds("ss -ltn | grep -q ':43000 '", timeout=30)
        proton2.wait_until_succeeds("echo | nc -w 3 10.2.0.2 43000 | grep -qx seeder", timeout=30)
        client.fail("nft list set inet mullvad-egress-proton-inbound forwarded | grep -q 42000")

    with subtest("fallback: no server answers, the users leave through Mullvad, never the uplink"):
        proton2.succeed("wg set wg0 peer ${clientPub} remove")
        inv = client.succeed("systemctl show -p InvocationID --value mullvad-egress-proton-dns.service").strip()
        seeder_inv = client.succeed("systemctl show -p InvocationID --value seeder.service").strip()
        log = failover(FAILOVER_MAX_AGE=1, FAILOVER_WAIT=5)
        assert "moved to wg-mv-crawler" in log, log
        # onto the fallback (no port forwarding): the failover restarts it
        assert client.succeed("systemctl show -p InvocationID --value seeder.service").strip() != seeder_inv
        client.succeed("test -e /var/lib/mullvad-egress-proton-failover/fallback")
        client.fail("ip route show table 51832 | grep -q default")
        assert exit_of() == "mullvad 10.64.0.3", exit_of()
        # DNS: the resolver restarted onto Mullvad's in-tunnel resolver
        assert client.succeed("systemctl show -p InvocationID --value mullvad-egress-proton-dns.service").strip() != inv
        client.wait_until_succeeds("runuser -u torrent -- dig +short +time=3 +tries=1 @127.0.0.154 ${marker} | grep -qx 203.0.113.64", timeout=60)
        rc, out = as_torrent("dig +short +time=2 +tries=1 @192.168.1.2 ${marker}")
        assert rc != 0 or out.strip() == "", f"the uplink resolver answered on the fallback: {out}"
        # Proton's gateway is not reached through the fallback
        rc, out = as_torrent("curl -sS --max-time 3 http://10.2.0.1/")
        assert rc != 0, f"10.2.0.1 through the fallback: {out}"
        # no port forwarding on the fallback: a round skips, nothing comes in
        pf_round()
        client.succeed("journalctl -u mullvad-egress-proton-portforward --no-pager -o cat | grep -q 'on the fallback tunnel'")
        relaymv.fail("nc -z -w 3 10.64.0.3 43000")
        # a second run on the fallback: routes stay out, no new restart
        inv = client.succeed("systemctl show -p InvocationID --value mullvad-egress-proton-dns.service").strip()
        failover(FAILOVER_MAX_AGE=1, FAILOVER_WAIT=2)
        client.fail("ip route show table 51832 | grep -q default")
        assert client.succeed("systemctl show -p InvocationID --value mullvad-egress-proton-dns.service").strip() == inv
        assert exit_of() == "mullvad 10.64.0.3", exit_of()
        # networkd puts the routes back (as at its restart, a deploy):
        # restore takes them out again
        client.succeed("ip route replace default dev wg-proton table 51832 proto static scope link")
        client.succeed("systemctl restart mullvad-egress-proton-failover-restore.service")
        client.fail("ip route show table 51832 | grep -q default")
        assert exit_of() == "mullvad 10.64.0.3", exit_of()

    with subtest("fallback, Mullvad down too: nothing leaves at all"):
        client.succeed("ip link set wg-mv-crawler down")
        rc, out = as_torrent("curl -sS --max-time 3 http://203.0.113.10/")
        assert rc == 7, f"both tunnels down: curl exited {rc}: {out}"
        client.succeed("ip link set wg-mv-crawler up")
        client.wait_until_succeeds("ip route show table 51831 | grep -q 'default dev wg-mv-crawler'", timeout=60)
        client.wait_until_succeeds("runuser -u torrent -- curl -sS --max-time 3 http://203.0.113.10/ | grep -qx 'mullvad 10.64.0.3'", timeout=60)

    with subtest("back: a Proton server answers again, the users return and get a port"):
        proton.succeed("wg set wg0 peer ${clientPub} allowed-ips 10.2.0.2/32,${clientV6}")
        # the next run finds it (whichever peer the last run left)
        seeder_inv = client.succeed("systemctl show -p InvocationID --value seeder.service").strip()
        log = failover(FAILOVER_WAIT=10)
        assert "back on it" in log, log
        assert client.succeed("systemctl show -p InvocationID --value seeder.service").strip() == seeder_inv
        client.fail("test -e /var/lib/mullvad-egress-proton-failover/fallback")
        client.succeed("ip route show table 51832 | grep -q 'default dev wg-proton'")
        client.wait_until_succeeds("runuser -u torrent -- curl -sS --max-time 3 http://203.0.113.10/ | grep -qx 10.2.0.2", timeout=30)
        client.wait_until_succeeds("runuser -u torrent -- dig +short +time=3 +tries=1 @127.0.0.154 ${marker} | grep -qx 203.0.113.53", timeout=60)
        pf_round()
        assert client.succeed("cat ${portFile}").strip() == "42000"
        client.wait_until_succeeds("ss -ltn | grep -q ':42000 '", timeout=30)
        proton.wait_until_succeeds("echo | nc -w 3 10.2.0.2 42000 | grep -qx seeder", timeout=30)

    with subtest("data path: a server that handshakes but drops IPv6 is left for one passing both"):
        # proton keeps answering and forwarding IPv4, but drops every
        # IPv6 packet of the client (MY#10's shape); proton2 passes both
        proton2.succeed("wg set wg0 peer ${clientPub} allowed-ips 10.2.0.2/32,${clientV6}")
        proton.succeed("wg set wg0 peer ${clientPub} allowed-ips 10.2.0.2/32")
        assert exit_of("curl -sS -4 --max-time 3 ${probe4}") == "10.2.0.2", exit_of("curl -sS -4 --max-time 3 ${probe4}")
        dns_inv = client.succeed("systemctl show -p InvocationID --value mullvad-egress-proton-dns.service").strip()
        seeder_inv = client.succeed("systemctl show -p InvocationID --value seeder.service").strip()
        # one run: noted, no move yet (hysteresis)
        log = failover(FAILOVER_WAIT=10)
        assert "passes no IPv6" in log and "1 run(s) in a row" in log, log
        client.succeed("wg show wg-proton endpoints | grep -qF '192.0.2.2:51820'")
        assert client.succeed("systemctl show -p InvocationID --value mullvad-egress-proton-dns.service").strip() == dns_inv
        # the second run in a row searches and moves to proton2, which
        # resets every connection for 6 s after the client's handshake
        # (Proton's warm-up): the probe rides it out, no "no IPv4"
        proton2.succeed("systemd-run --unit=warmup ${warmup} 6")
        proton2.wait_until_succeeds("grep -qx armed /tmp/warmup.log", timeout=10)
        log = failover(FAILOVER_WAIT=10)
        assert "passes the data-path check" in log and "moved to ${proton2Endpoint}" in log, log
        assert "passes no IPv4" not in log, log
        rc, warm = proton2.execute("cat /tmp/warmup.log")
        if "warm from" not in warm:
            print(proton2.execute("systemctl status warmup --no-pager; nft list table inet warmup")[1])
        assert "warm from" in warm, warm
        # the warm-up really reset the probe's first connections
        resets = [int(l.split()[2]) for l in warm.splitlines() if l.startswith("reset packets ")]
        assert resets and resets[0] > 0, warm
        client.succeed("wg show wg-proton endpoints | grep -qF '${proton2Endpoint}'")
        client.succeed("grep -qxF '${proton2Pub}' /var/lib/mullvad-egress-proton-failover/relay")
        client.succeed("grep -qF '${serverPub}' /var/lib/mullvad-egress-proton-failover/degraded")
        client.fail("test -e /var/lib/mullvad-egress-proton-failover/searching")
        client.fail("test -e /var/lib/mullvad-egress-proton-failover/fallback")
        # the resolver restarted, the seeder is the port forwarder's (once)
        assert client.succeed("systemctl show -p InvocationID --value mullvad-egress-proton-dns.service").strip() != dns_inv
        assert client.succeed("systemctl show -p InvocationID --value seeder.service").strip() == seeder_inv
        client.wait_until_succeeds("runuser -u torrent -- curl -sS -6 --max-time 3 ${probe6} | grep -qx 'proton2 2a07:b944::2:2'", timeout=30)
        pf_round()
        assert client.succeed("cat ${portFile}").strip() == "43000"
        assert client.succeed("systemctl show -p InvocationID --value seeder.service").strip() != seeder_inv
        # settled: the next runs leave it alone
        seeder_inv = client.succeed("systemctl show -p InvocationID --value seeder.service").strip()
        dns_inv = client.succeed("systemctl show -p InvocationID --value mullvad-egress-proton-dns.service").strip()
        failover()
        client.succeed("wg show wg-proton endpoints | grep -qF '${proton2Endpoint}'")
        assert client.succeed("systemctl show -p InvocationID --value mullvad-egress-proton-dns.service").strip() == dns_inv

    with subtest("data path: the port forwarder waits while a search moves the peer"):
        client.succeed("date +%s > /var/lib/mullvad-egress-proton-failover/searching")
        pf_round()
        client.succeed("journalctl -u mullvad-egress-proton-portforward --no-pager -o cat | grep -q 'the failover is searching'")
        assert client.succeed("cat ${portFile}").strip() == "43000"
        # the next failover run (holding the lock: no search runs) clears it
        failover()
        client.fail("test -e /var/lib/mullvad-egress-proton-failover/searching")

    with subtest("data path: every server IPv4-only keeps the best one, with a warning, no fallback"):
        # proton2 dies; proton answers but still drops IPv6: taken anyway
        proton2.succeed("wg set wg0 peer ${clientPub} remove")
        log = failover(FAILOVER_MAX_AGE=1, FAILOVER_WAIT=10)
        assert "no relay passes the data-path check; on 192.0.2.2:51820 (no IPv6)" in log, log
        client.succeed("wg show wg-proton endpoints | grep -qF '192.0.2.2:51820'")
        client.fail("test -e /var/lib/mullvad-egress-proton-failover/fallback")
        client.succeed("ip route show table 51832 | grep -q 'default dev wg-proton'")
        client.wait_until_succeeds("runuser -u torrent -- curl -sS -4 --max-time 3 ${probe4} | grep -qx 10.2.0.2", timeout=30)
        pf_round()
        assert client.succeed("cat ${portFile}").strip() == "42000"
        # no flapping: the next runs stay on it and restart nothing
        seeder_inv = client.succeed("systemctl show -p InvocationID --value seeder.service").strip()
        dns_inv = client.succeed("systemctl show -p InvocationID --value mullvad-egress-proton-dns.service").strip()
        for _ in range(3):
            log = failover(FAILOVER_WAIT=10)
            assert "switching" not in log, log
        client.succeed("wg show wg-proton endpoints | grep -qF '192.0.2.2:51820'")
        assert client.succeed("systemctl show -p InvocationID --value seeder.service").strip() == seeder_inv
        assert client.succeed("systemctl show -p InvocationID --value mullvad-egress-proton-dns.service").strip() == dns_inv
        # IPv6 back on proton: passes both again, the degraded count ends
        proton.succeed("wg set wg0 peer ${clientPub} allowed-ips 10.2.0.2/32,${clientV6}")
        failover(FAILOVER_WAIT=10)
        client.fail("test -e /var/lib/mullvad-egress-proton-failover/grade")
        client.wait_until_succeeds("runuser -u torrent -- curl -sS -6 --max-time 3 ${probe6} | grep -qx 2a07:b944::2:2", timeout=30)

    with subtest("tunnel down: no traffic leaves, the gateway is not reached off the tunnel"):
        # both links: with only wg-proton down its users would take the
        # fallback (its 6002 rules hang off the crawler's link)
        client.succeed("ip link set wg-mv-crawler down")
        client.succeed("ip link set wg-proton down")
        rc, out = as_torrent("curl -sS --max-time 3 http://203.0.113.10/")
        assert rc == 7, f"tunnel down: curl exited {rc} (7 = refused at once): {out}"
        rc, out = as_torrent("dig +short +time=2 +tries=1 @127.0.0.154 ${marker}")
        assert out.strip() != "198.51.100.53", "the tunnel resolver answered over the uplink"
        # even root: the provider's in-tunnel addresses only through it
        rc, out = client.execute("curl -sS --max-time 3 http://10.2.0.1/")
        assert rc == 7, f"10.2.0.1 off the tunnel: curl exited {rc}: {out}"
        # a round fails (after its retries) and keeps the last port
        client.fail("systemctl start mullvad-egress-proton-portforward.service")
        assert client.succeed("cat ${portFile}").strip() == "42000"
        client.succeed("journalctl -u mullvad-egress-proton-portforward --no-pager -o cat | grep -q 'no usable mapping from 10.2.0.1 after'")
  '';
}
