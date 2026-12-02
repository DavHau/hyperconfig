# ./default.nix: `site` plays a routed site LAN (playa's 192.168.10.0/24 and
# fd2a:8abf:35da::/48, from home-networks) behind a zt-eu route, as som
# sees it. A refused user's connections there are refused at once; an
# unlisted user (roman on som) and root still get through, and the refused
# user still reaches the same host outside those prefixes. A noLan user
# (`nolan`) reaches no LAN address at all (v4, ULA, the "public" /64, the
# home LAN's public prefixes from home-networks), no yggdrasil address
# but its allowed one (vit's, on som), no multicast or broadcast; only the
# client's own addresses and its allow entries. sshd gives it no
# forwarding, even to a destination its uid may reach. A second noLan user
# (`nolanfwd`) with sshLocalForwards gets local TCP forwarding to exactly
# those destinations (still under its uid's nftables rules), nothing else.
{ pkgs }:
let
  snakeOil = import "${pkgs.path}/nixos/tests/ssh-keys.nix" pkgs;
in
pkgs.testers.runNixOSTest {
  name = "zt-eu-lan-guard";
  globalTimeout = 600;

  # Container tests (systemd-nspawn, no VM): the guard is an nftables
  # table, which works in a container's own netns on the host kernel.
  # 192.168.1.2 / 2001:db8:1::2 (machines are numbered by name).
  containers.site = {
    networking.firewall.enable = false;
    networking.interfaces.eth1.ipv4.addresses = [
      {
        address = "192.168.10.5";
        prefixLength = 24;
      }
    ];
    networking.interfaces.eth1.ipv6.addresses = [
      {
        address = "fd2a:8abf:35da::5";
        prefixLength = 64;
      }
      # yggdrasil: the allowed one (vit's role) and another fleet machine.
      {
        address = "201::5";
        prefixLength = 64;
      }
      {
        address = "202::5";
        prefixLength = 64;
      }
      # the home LAN's router WAN link (home-networks' publicLanPrefixes)
      {
        address = "2405:9800:b014::5";
        prefixLength = 64;
      }
      # "the internet": in no refused range
      {
        address = "2001:db8:9::5";
        prefixLength = 64;
      }
    ];
    services.nginx = {
      enable = true;
      virtualHosts.lan = {
        default = true;
        locations."/".return = ''200 "lan\n"'';
      };
    };
  };

  containers.client =
    { lib, pkgs, ... }:
    {
      imports = [ ./default.nix ];
      networking.nftables.enable = true;
      # The site's LAN via its router, as zt-eu's managed routes install it.
      networking.interfaces.eth1.ipv4.routes = [
        {
          address = "192.168.10.0";
          prefixLength = 24;
          via = "192.168.1.2";
        }
      ];
      networking.interfaces.eth1.ipv6.routes =
        map
          (p: {
            address = p;
            prefixLength = if p == "fd2a:8abf:35da::" then 48 else 64;
            via = "2001:db8:1::2";
          })
          [
            "fd2a:8abf:35da::"
            "201::"
            "202::"
            "2405:9800:b014::"
            "2001:db8:9::"
          ];
      users.users.agent = {
        isNormalUser = true;
        uid = 1300;
      };
      users.users.roman = {
        isNormalUser = true;
        uid = 1301;
      };
      # noLan: no LAN at all but this host and its allow entry; the
      # LAN's "public" /64 is 2001:db8:1::/64 here.
      users.users.nolan = {
        isNormalUser = true;
        uid = 1302;
      };
      users.users.nolanfwd = {
        isNormalUser = true;
        uid = 1303;
      };
      # A shared local service's account.
      users.users.svc = {
        isSystemUser = true;
        group = "svc";
        uid = 1304;
      };
      users.groups.svc = { };
      hyper.ztEuLanGuard.refusedUsers = [ "agent" ];
      hyper.ztEuLanGuard.noLan = {
        users = [
          "nolan"
          "nolanfwd"
        ];
        # Loopback, an allowed LAN address, and a LAN address its uid may
        # not reach (sshd forwards, nftables refuses).
        sshLocalForwards.nolanfwd = [
          "127.0.0.1:*"
          "192.168.10.5:80"
          "[fd2a:8abf:35da::5]:80"
        ];
        allow.nolanfwd = [
          {
            address = "192.168.10.5";
            ports = [ 80 ];
          }
          {
            address = "201::5";
            ports = [ 80 ];
          }
        ];
        prefixes = [ "2001:db8:1::/64" ];
        # A unit noLan users could make fetch for them (ollama's role).
        relayServices = [ "relay" ];
        # Local ports: nginx's 80 for everyone; 8890 only when `svc`
        # answers; 9555 for nolanfwd alone (roman's).
        localPorts = [
          { port = 80; }
          {
            port = 8890;
            owner = "svc";
          }
          # a DynamicUser service's (ollama's case on som)
          {
            port = 9666;
            dynamicUser = true;
          }
        ];
        localPortsFor.nolanfwd = [
          {
            port = 9555;
            owner = "roman";
          }
        ];
        allow.nolan = [
          {
            address = "192.168.10.5";
            ports = [ 80 ];
          }
          {
            address = "201::5";
            ports = [
              22
              80
            ];
          }
        ];
      };
      # This host's own service, on its LAN address.
      services.nginx = {
        enable = true;
        virtualHosts.self = {
          default = true;
          locations."/".return = ''200 "self\n"'';
        };
      };
      networking.firewall.allowedTCPPorts = [ 80 ];
      # sshd for the forwarding cases. StrictModes off: the test
      # container's / and /nix/store are not root-owned.
      services.openssh = {
        enable = true;
        startWhenNeeded = false;
        settings.StrictModes = false;
      };
      # A password (unused) so sshd does not see the accounts as locked.
      users.users.nolan = {
        initialPassword = "x";
        openssh.authorizedKeys.keys = [ snakeOil.snakeOilPublicKey ];
      };
      users.users.roman = {
        initialPassword = "x";
        openssh.authorizedKeys.keys = [ snakeOil.snakeOilPublicKey ];
      };
      users.users.nolanfwd = {
        initialPassword = "x";
        openssh.authorizedKeys.keys = [ snakeOil.snakeOilPublicKey ];
      };
      environment.systemPackages = [
        pkgs.curl
        pkgs.python3
      ];
      systemd.services.relay = {
        serviceConfig.ExecStart = "${pkgs.coreutils}/bin/true";
      };
      # What microvm.nix's host module sets; the guard must win over it.
      environment.etc."qemu/bridge.conf".text = lib.mkDefault "allow all\n";
      # Build uids inside this container's 64k uid map (the module renders
      # the range from these settings; the fleet keeps nix's defaults).
      nix.settings.start-id = 40000;
      nix.settings.id-count = 1000;
    };

  testScript = ''
    lan = ["http://192.168.10.5/", "http://[fd2a:8abf:35da::5]/"]
    other = ["http://192.168.1.2/", "http://[2001:db8:1::2]/"]

    def curl(user, url):
        return client.execute(f"runuser -u {user} -- curl -sS --max-time 5 '{url}' 2>&1")

    start_all()
    site.wait_for_unit("nginx.service")
    client.wait_for_unit("multi-user.target")
    client.wait_until_succeeds("curl -sS --max-time 2 http://192.168.10.5/", timeout=60)
    client.wait_until_succeeds("curl -sS --max-time 2 http://[fd2a:8abf:35da::5]/", timeout=60)

    with subtest("the ruleset names every routed site prefix from home-networks"):
        rules = client.succeed("nft list table inet zt-eu-lan-guard")
        for p in ["192.168.10.0/24", "192.168.20.0/24", "fd2a:8abf:35da::/48", "fd99:a769:4eae::/48", "1300"]:
            assert p in rules, f"{p} missing:\n{rules}"
        # roman (unlisted) is in no uid match; 1301 appears only as the
        # owner of nolanfwd's port 9555.
        assert "skuid 1301 jump" not in rules and "1301 }" not in rules.split("chain guarded")[0], rules
        assert "chain nolan_1302" in rules, rules

    with subtest("a refused user is refused at once, v4 and v6"):
        for url in lan:
            rc, out = curl("agent", url)
            # 7 = could not connect (reset); 28 would be a timeout.
            assert rc == 7, f"agent {url}: curl exited {rc}: {out}"

    with subtest("unlisted users and root still reach the site LAN"):
        for user in ["roman", "root"]:
            for url in lan:
                rc, out = curl(user, url)
                assert rc == 0 and out.strip() == "lan", f"{user} {url}: {rc} {out}"

    with subtest("the refused user still reaches the host outside those prefixes"):
        for url in other:
            rc, out = curl("agent", url)
            assert rc == 0 and out.strip() == "lan", f"agent {url}: {rc} {out}"

    with subtest("noLan: every LAN address refused, v4 and v6, the /64 included"):
        for url in ["http://192.168.1.2/", "http://[2001:db8:1::2]/", "http://[fd2a:8abf:35da::5]/"]:
            rc, out = curl("nolan", url)
            assert rc == 7, f"nolan {url}: curl exited {rc}: {out}"

    with subtest("noLan: refused inside the user's own user namespace too"):
        # Guarded users get no subordinate ids, unguarded normal users
        # keep them (nixpkgs' default), so the setting is what differs.
        for f in ["/etc/subuid", "/etc/subgid"]:
            names = [l.split(":")[0] for l in client.succeed(f"cat {f}").split()]
            for u in ["agent", "nolan", "nolanfwd"]:
                assert u not in names, f"{u} in {f}: {names}"
            assert "roman" in names, f"roman missing in {f}: {names}"
        # Mapping subordinate ids (what podman does) needs /etc/subuid.
        # Only meaningful where newuidmap works at all (roman, who has a
        # range, can map); inside an nspawn test container it fails with
        # EPERM for everyone, and only the files above prove it.
        rc, out = client.execute("runuser -u roman -- unshare --map-auto --map-root-user true 2>&1")
        if rc == 0:
            rc, out = client.execute("runuser -u nolan -- unshare --map-auto --map-root-user true 2>&1")
            assert rc != 0, f"nolan mapped subordinate ids: {out}"
        else:
            print(f"newuidmap unavailable here ({out.strip()}): subordinate mapping checked by config only")
        # A namespace mapping only the user's own uid keeps its kuid, so
        # its sockets still carry the user's uid for the rules.
        rc, out = client.execute("runuser -u nolan -- unshare --map-root-user id -u 2>&1")
        if rc == 0:
            assert out.strip() == "0", out
            for url in ["http://192.168.1.2/", "http://[fd2a:8abf:35da::5]/"]:
                rc, out = client.execute(f"runuser -u nolan -- unshare --map-root-user curl -sS --max-time 5 '{url}' 2>&1")
                assert rc == 7, f"nolan in a userns {url}: curl exited {rc}: {out}"
            rc, out = client.execute("runuser -u nolan -- unshare --map-root-user curl -sS --max-time 5 http://127.0.0.1/ 2>&1")
            assert rc == 0 and out.strip() == "self", f"nolan in a userns, own host: {rc} {out}"
        else:
            print(f"unprivileged user namespaces unavailable here ({out.strip()}): config checked only")

    with subtest("noLan: this host's own addresses and the allow entry still pass"):
        client.wait_for_unit("nginx.service")
        for url in ["http://192.168.1.1/", "http://[2001:db8:1::1]/", "http://127.0.0.1/"]:
            rc, out = curl("nolan", url)
            assert rc == 0 and out.strip() == "self", f"nolan {url}: {rc} {out}"
        rc, out = curl("nolan", "http://192.168.10.5/")
        assert rc == 0 and out.strip() == "lan", f"nolan allow: {rc} {out}"

    with subtest("noLan: yggdrasil only to the allowed address, no router WAN"):
        rc, out = curl("nolan", "http://[201::5]/")
        assert rc == 0 and out.strip() == "lan", f"nolan ygg allow: {rc} {out}"
        for url in ["http://[202::5]/", "http://[2405:9800:b014::5]/"]:
            rc, out = curl("nolan", url)
            assert rc == 7, f"nolan {url}: curl exited {rc}: {out}"
            rc, out = curl("roman", url)
            assert rc == 0 and out.strip() == "lan", f"roman {url}: {rc} {out}"
        rules = client.succeed("nft list chain inet zt-eu-lan-guard nolan_1302")
        for p in ["200::/7", "ff00::/8", "224.0.0.0/4", "255.255.255.255", "2405:9800:b014::/64", "2405:9800:b901:94e3::/64", "ct state established"]:
            assert p in rules, f"{p} missing:\n{rules}"

    with subtest("noLan: multicast and broadcast refused (sendto fails), others still send"):
        # Each datagram leaves with an explicit source/interface, so only
        # the guard can stop it.
        send = {
            "mcast4": "s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM);s.setsockopt(socket.IPPROTO_IP,socket.IP_MULTICAST_IF,socket.inet_aton('192.168.1.1'));s.sendto(b'x',('224.0.0.251',5353))",
            "bcast4": "s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM);s.setsockopt(socket.SOL_SOCKET,socket.SO_BROADCAST,1);s.bind(('192.168.1.1',0));s.sendto(b'x',('255.255.255.255',9))",
            "mcast6": "s=socket.socket(socket.AF_INET6,socket.SOCK_DGRAM);s.sendto(b'x',('ff02::1',9,0,socket.if_nametoindex('eth1')))",
        }
        for name, code in send.items():
            cmd = f"python3 -c \"import socket;{code}\" 2>&1"
            rc, out = client.execute(f"runuser -u nolan -- {cmd}")
            assert rc != 0 and "Operation not permitted" in out, f"nolan {name}: {rc} {out}"
            client.succeed(f"runuser -u roman -- {cmd}")

    with subtest("noLan: sshd forwards nothing for it, even where its uid may connect"):
        client.wait_for_unit("sshd.service")
        client.succeed("install -m 600 ${snakeOil.snakeOilPrivateKey} /root/k")
        # -F none: the container's /nix/store is not root-owned, which ssh
        # refuses for systemd's ssh_config.d include.
        ssh = "ssh -F none -i /root/k -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes"
        req = "printf 'GET / HTTP/1.0\\r\\n\\r\\n' | "
        # 192.168.10.5:80 is in nolan's allow list: only sshd stops this.
        rc, out = client.execute(f"{req}{ssh} -W 192.168.10.5:80 roman@127.0.0.1 2>&1")
        assert rc == 0 and "lan" in out, f"roman -W: {rc} {out}"
        rc, out = client.execute(f"{req}{ssh} -W 192.168.10.5:80 nolan@127.0.0.1 2>&1")
        assert rc != 0 and "prohibited" in out, f"nolan -W: {rc} {out}"
        rc, out = client.execute(f"timeout 20 {ssh} -o ExitOnForwardFailure=yes -N -R 9999:192.168.10.5:80 nolan@127.0.0.1 2>&1")
        assert rc != 0 and rc != 124, f"nolan -R: {rc} {out}"
        rc, out = client.execute(f"{ssh} nolan@127.0.0.1 id -un")
        assert rc == 0 and out.strip() == "nolan", f"nolan plain ssh: {rc} {out}"

    with subtest("noLan local ports: own listeners, the allowlist by owner, nothing else"):
        # A one-shot TCP server answering its own name, as `user`.
        def serve(user, addr, port, unit):
            fam = "AF_INET6" if ":" in addr else "AF_INET"
            code = (f"import socket;s=socket.socket(socket.{fam});"
                    "s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1);"
                    f"s.bind(('{addr}',{port}));s.listen(8)\n"
                    "while True:\n c,_=s.accept();open('/tmp/accepts-" + unit + "','a').write('x');c.recv(4096);c.sendall(b'HTTP/1.0 200 OK\\r\\n\\r\\n" + user + "\\n');c.close()")
            client.succeed(f"systemd-run --unit={unit} -p User={user} -p PrivateTmp=no ${pkgs.python3}/bin/python3 -c \"{code}\"")
            client.wait_until_succeeds(f"ss -ltnH | grep -q '{addr if ':' not in addr else '[' + addr + ']'}:{port} '", timeout=30)

        def stop(unit):
            client.succeed(f"systemctl stop {unit}")

        def reaches(user, url, want):
            rc, out = curl(user, url)
            assert rc == 0 and out.strip() == want, f"{user} {url}: {rc} {out}"

        def refused(user, url):
            rc, out = curl(user, url)
            # 7: reset (the SYN retransmit after the dropped SYN-ACK), never
            # 28 (a hang) and never the server's answer.
            assert rc == 7, f"{user} {url}: expected refusal, curl exited {rc}: {out}"

        client.succeed("rm -f /tmp/accepts-*")
        # Another account's ad hoc loopback server (a CDP port, a proxy):
        # LAN-capable roman and root reach it, the noLan users don't.
        serve("roman", "127.0.0.1", 9333, "relay4")
        serve("roman", "::1", 9333, "relay6")
        serve("roman", "192.168.1.1", 9334, "relaylan")
        for url in ["http://127.0.0.1:9333/", "http://[::1]:9333/", "http://192.168.1.1:9334/"]:
            reaches("roman", url, "roman")
            reaches("root", url, "roman")
            refused("nolan", url)
            refused("nolanfwd", url)
        # ... nor through sshd's local forwarding (PermitOpen allows it).
        rc, out = client.execute(f"{req}timeout 20 {ssh} -W 127.0.0.1:9333 nolanfwd@127.0.0.1 2>&1")
        assert rc != 0 and rc != 124 and "roman" not in out, f"nolanfwd -W 9333: {rc} {out}"

        # Its own listener, on any port: reachable for it, not for the other.
        serve("nolan", "127.0.0.1", 9444, "own")
        reaches("nolan", "http://127.0.0.1:9444/", "nolan")
        refused("nolanfwd", "http://127.0.0.1:9444/")
        reaches("roman", "http://127.0.0.1:9444/", "nolan")
        stop("own")

        # An owned allowlist port: only while its owner answers there.
        serve("svc", "127.0.0.1", 8890, "svc")
        reaches("nolan", "http://127.0.0.1:8890/", "svc")
        reaches("nolanfwd", "http://127.0.0.1:8890/", "svc")
        stop("svc")
        serve("roman", "127.0.0.1", 8890, "squat")
        refused("nolan", "http://127.0.0.1:8890/")
        stop("squat")

        # A DynamicUser service's port: only a dynamic uid answers there.
        client.succeed("systemd-run --unit=dyn -p DynamicUser=yes ${pkgs.python3}/bin/python3 -m http.server --bind 127.0.0.1 9666")
        client.wait_until_succeeds("ss -ltnH | grep -q '127.0.0.1:9666 '", timeout=30)
        rc, out = curl("nolan", "http://127.0.0.1:9666/")
        assert rc == 0, f"nolan dynamic: {rc} {out}"
        stop("dyn")
        serve("roman", "127.0.0.1", 9666, "dynsquat")
        refused("nolan", "http://127.0.0.1:9666/")
        stop("dynsquat")

        # A per-user port: that user only.
        serve("roman", "127.0.0.1", 9555, "peruser")
        reaches("nolanfwd", "http://127.0.0.1:9555/", "roman")
        refused("nolan", "http://127.0.0.1:9555/")
        stop("peruser")

        # A refused connection never reached the server's accept():
        # relay4 accepted exactly the two allowed curls (roman, root).
        n = client.succeed("cat /tmp/accepts-relay4").strip()
        assert n == "xx", f"relay4 accepted {len(n)} connections, want 2"
        # MPTCP (protocol 262; its subflows are kernel sockets grafted to
        # the user's socket) meets the same rules, as client and listener.
        def mptcp(user, host, port):
            fam = "AF_INET6" if ":" in host else "AF_INET"
            code = (f"import socket;c=socket.socket(socket.{fam},socket.SOCK_STREAM,262);c.settimeout(5);"
                    f"c.connect(('{host}',{port}));c.sendall(b'GET / HTTP/1.0\\r\\n\\r\\n');print(c.recv(200))")
            return client.execute(f"runuser -u {user} -- python3 -c \"{code}\" 2>&1")
        rc, out = mptcp("nolan", "127.0.0.1", 80)
        assert rc == 0 and "self" in out, f"nolan mptcp allowed: {rc} {out}"
        for host, port in [("127.0.0.1", 9333), ("fd2a:8abf:35da::5", 80)]:
            rc, out = mptcp("nolan", host, port)
            assert rc != 0 and "roman" not in out and "lan" not in out, f"nolan mptcp {host}:{port}: {rc} {out}"
        mcode = ("import socket;s=socket.socket(socket.AF_INET,socket.SOCK_STREAM,262);"
                 "s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1);s.bind(('127.0.0.1',9335));s.listen(8)\n"
                 "while True:\n c,_=s.accept();c.recv(4096);c.sendall(b'HTTP/1.0 200 OK\\r\\n\\r\\nroman\\n');c.close()")
        client.succeed(f"systemd-run --unit=mptcpsrv -p User=roman ${pkgs.python3}/bin/python3 -c \"{mcode}\"")
        client.wait_until_succeeds("ss -ltnH | grep -q '127.0.0.1:9335 '", timeout=30)
        reaches("roman", "http://127.0.0.1:9335/", "roman")
        refused("nolan", "http://127.0.0.1:9335/")
        rc, out = mptcp("nolan", "127.0.0.1", 9335)
        assert rc != 0 and "roman" not in out, f"nolan mptcp to mptcp listener: {rc} {out}"
        stop("mptcpsrv")

        # UDP to a local port other than DNS fails at sendto.
        code = "import socket;s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM);s.sendto(b'x',('127.0.0.1',9333))"
        rc, out = client.execute(f"runuser -u nolan -- python3 -c \"{code}\" 2>&1")
        assert rc != 0 and "Operation not permitted" in out, f"nolan udp: {rc} {out}"
        client.succeed(f"runuser -u roman -- python3 -c \"{code}\"")
        # A TCP Fast Open SYN (its data could reach the server before the
        # owner check) is refused; a plain user's goes through.
        tfo = "import socket;s=socket.socket();s.sendto(b'GET / HTTP/1.0\\r\\n\\r\\n',socket.MSG_FASTOPEN,('127.0.0.1',80));s.settimeout(5);print(s.recv(64))"
        rc, out = client.execute(f"runuser -u nolan -- python3 -c \"{tfo}\" 2>&1")
        assert rc != 0 and ("ConnectionRefused" in out or "ConnectionReset" in out), f"nolan tfo: {rc} {out}"
        client.succeed(f"runuser -u roman -- python3 -c \"{tfo}\"")
        rules = client.succeed("nft list chain inet zt-eu-lan-guard local_answer")
        assert "8890 . 1304" in rules, rules
        for u in ["relay4", "relay6", "relaylan"]:
            stop(u)

    with subtest("noLan sshLocalForwards: local TCP to exactly those, under the uid's rules"):
        # Allowed by sshd and nftables: loopback, the allowed LAN address.
        for dest, want in [("127.0.0.1:80", "self"), ("192.168.10.5:80", "lan")]:
            rc, out = client.execute(f"{req}{ssh} -W {dest} nolanfwd@127.0.0.1 2>&1")
            assert rc == 0 and want in out, f"nolanfwd -W {dest}: {rc} {out}"
        # In nftables' allow but not in PermitOpen: sshd refuses.
        rc, out = client.execute(f"{req}{ssh} -W [201::5]:80 nolanfwd@127.0.0.1 2>&1")
        assert rc != 0 and "prohibited" in out, f"nolanfwd -W 201::5: {rc} {out}"
        # In PermitOpen but not allowed for its uid: nftables refuses.
        rc, out = client.execute(f"{req}timeout 20 {ssh} -W [fd2a:8abf:35da::5]:80 nolanfwd@127.0.0.1 2>&1")
        assert rc != 0 and rc != 124 and "lan" not in out, f"nolanfwd -W fd2a: {rc} {out}"
        # No remote forwarding.
        rc, out = client.execute(f"timeout 20 {ssh} -o ExitOnForwardFailure=yes -N -R 9999:127.0.0.1:80 nolanfwd@127.0.0.1 2>&1")
        assert rc != 0 and rc != 124, f"nolanfwd -R: {rc} {out}"
        # Every other kind of forwarding stays off, and nolan's block is
        # untouched by nolanfwd's.
        cfg = client.succeed("sshd -T -C user=nolanfwd,host=x,addr=127.0.0.1").lower()
        for line in ["allowtcpforwarding local", "allowstreamlocalforwarding no", "allowagentforwarding no",
                     "x11forwarding no", "permittunnel no", "permitlisten none", "disableforwarding no"]:
            assert line in cfg.splitlines(), f"nolanfwd sshd: {line} missing:\n{cfg}"
        cfg = client.succeed("sshd -T -C user=nolan,host=x,addr=127.0.0.1").lower()
        for line in ["disableforwarding yes", "permitopen none", "permitlisten none"]:
            assert line in cfg.splitlines(), f"nolan sshd: {line} missing:\n{cfg}"

    with subtest("noLan: relay units denied every noLan range, not loopback; no qemu bridge"):
        # The property only: inside this nspawn test container systemd's
        # cgroup IP filter did not take effect (a curl unit still got
        # through); on som the same deny list refuses the LAN with
        # internet still open (checked with systemd-run).
        deny = client.succeed("systemctl show relay.service -p IPAddressDeny")
        for p in ["192.168.0.0/16", "10.0.0.0/8", "200::/7", "fc00::/7", "2001:db8:1::/64", "224.0.0.0/4"]:
            assert p in deny, f"{p} missing: {deny}"
        assert "127.0.0.0/8" not in deny and "::1/128" not in deny, deny
        assert client.succeed("cat /etc/qemu/bridge.conf").strip() == ""

    with subtest("nix build users: every guarded range refused, the internet open"):
        # A fetcher's socket as nftables sees it: a uid of auto-allocate-uids'
        # first block, or a classic nixbld user (group nixbld).
        # (nft merges subsumed prefixes, e.g. the site /24 into 192.168/16,
        # in its listing; the curls below test those.)
        rules = client.succeed("nft list table inet nix-build-egress")
        for p in ["2001:db8:1::/64", "2405:9800:b014::/64", "200::/7", "10.0.0.0/8", "fc00::/7"]:
            assert p in rules, f"{p} missing:\n{rules}"
        gid = client.succeed("getent group nixbld | cut -d: -f3").strip()
        builders = [
            "setpriv --reuid=40999 --regid=40999 --clear-groups",
            f"setpriv --reuid=30001 --regid={gid} --clear-groups",
        ]
        for b in builders:
            for url in ["http://192.168.10.5/", "http://[fd2a:8abf:35da::5]/", "http://[201::5]/",
                        "http://[2405:9800:b014::5]/", "http://[2001:db8:1::2]/", "http://127.0.0.1/"]:
                rc, out = client.execute(f"{b} curl -sS --max-time 5 '{url}' 2>&1")
                assert rc == 7, f"{b} {url}: curl exited {rc}: {out}"
            rc, out = client.execute(f"{b} curl -sS --max-time 5 'http://[2001:db8:9::5]/' 2>&1")
            assert rc == 0 and out.strip() == "lan", f"{b} internet: {rc} {out}"
        # root (the daemon's substitution) is not matched.
        rc, out = curl("root", "http://192.168.10.5/")
        assert rc == 0 and out.strip() == "lan", f"root: {rc} {out}"
  '';
}
