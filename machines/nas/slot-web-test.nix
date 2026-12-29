# nas's web front (./slot-web.nix, ./file-browser-roman.nix, ./smokeping.nix,
# the slot's port rules from nas's own config) with a stand-in for Roman's
# slot at the slot's address, a test CA (pebble) that validates every name
# at nas's port 80, as the public IPv4 does, and a client that plays the
# internet. Covered:
#   - an ACME client in the slot gets a certificate for its names, daten
#     included, while nas goes on renewing its own; only that path of daten
#     reaches the slot;
#   - nas's own sites: certificate, HTTP/2, a large upload, a websocket, the
#     login, and the client's address in the log for v4 and v6 (never one the
#     client claims in a PROXY header of its own);
#   - every name of the slot still ends at nas;
#   - nginx comes back after a reload and after a crash, and the config of
#     the real nas passes `nginx -t`.
{
  pkgs,
  inputs,
  nas, # nas's evaluated config
}:
let
  inherit (pkgs) lib;
  d = import ./container-slots-data.nix;
  acmeTests = "${pkgs.path}/nixos/tests/common/acme";
  password = "test-password";

  # GET: which backend this is and what it was told; POST: the body's
  # sha256; Upgrade: 101, then an echo.
  backend = pkgs.writers.writePython3 "backend" { flakeIgnore = [ "E501" ]; } ''
    import hashlib
    import http.server
    import sys


    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def reply(self, text):
            body = text.encode()
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            if self.headers.get("Upgrade"):
                self.send_response(101)
                self.send_header("Upgrade", self.headers["Upgrade"])
                self.send_header("Connection", "Upgrade")
                self.end_headers()
                self.wfile.write(self.rfile.readline())
                self.close_connection = True
                return
            self.reply(f"files of {sys.argv[3]}\n")

        def do_POST(self):
            left, digest = int(self.headers["Content-Length"]), hashlib.sha256()
            while left:
                chunk = self.rfile.read(min(left, 1 << 20))
                left -= len(chunk)
                digest.update(chunk)
            self.reply(digest.hexdigest() + "\n")


    http.server.ThreadingHTTPServer((sys.argv[1], int(sys.argv[2])), Handler).serve_forever()
  '';
  backendUnit = address: port: tag: {
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      ExecStart = "${backend} ${address} ${toString port} ${tag}";
      Restart = "always";
      RestartSec = 1;
    };
  };

  # one websocket round trip: the status line and the echo
  websocket = pkgs.writers.writePython3 "websocket" { flakeIgnore = [ "E501" ]; } ''
    import base64
    import socket
    import ssl
    import sys

    host, address, cafile, login = sys.argv[1:]
    ctx = ssl.create_default_context(cafile=cafile)
    with ctx.wrap_socket(socket.create_connection((address, 443), 10), server_hostname=host) as s:
        auth = base64.b64encode(login.encode()).decode()
        s.sendall(f"GET /ws HTTP/1.1\r\nHost: {host}\r\nAuthorization: Basic {auth}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n".encode())
        f = s.makefile("rb")
        print(f.readline().decode().strip())
        while f.readline().strip():
            pass
        s.sendall(b"echo me\n")
        print(f.readline().decode().strip())
  '';

  htpasswd =
    user:
    pkgs.runCommand "htpasswd-${user}" { nativeBuildInputs = [ pkgs.mkpasswd ]; } ''
      echo "${user}:$(mkpasswd -m sha-512 ${password})" > $out
    '';

  # What clan provides, as far as these modules use it.
  clanStub =
    { lib, ... }:
    {
      options.clan.core.vars.generators = lib.mkOption {
        type = lib.types.attrsOf lib.types.anything;
      };
    };

  lan = address: {
    networking.interfaces.eth1.ipv4.addresses = lib.mkForce [
      {
        inherit address;
        prefixLength = 24;
      }
    ];
  };
  hosts = {
    networking.hosts = lib.mkForce {
      "192.168.20.5" = [ "acme.test" ];
      # every name's IPv4 is nas
      "192.168.20.2" = [
        "roman.bruch-bu.de"
        "app.roman.bruch-bu.de"
        "daten.roman.bruch-bu.de"
        "daten.manu.bruch-bu.de"
        "smokeping.bruch-bu.de"
      ];
    };
  };
in
pkgs.testers.runNixOSTest {
  name = "nas-slot-web";
  globalTimeout = 1200;

  nodes.acme = {
    imports = [
      "${acmeTests}/server"
      (lan "192.168.20.5")
      hosts
    ];
    virtualisation.vlans = [ 1 ];
  };

  nodes.nas =
    { config, nodes, ... }:
    {
      imports = [
        clanStub
        "${acmeTests}/client"
        inputs.hyperhermes.nixosModules.container-slots
        ./slot-web.nix
        ./file-browser-roman.nix
        ./smokeping.nix
        ./firewall.nix
        hosts
      ];
      _module.args = { inherit inputs; };
      virtualisation.vlans = [
        1
        2
      ];
      virtualisation.memorySize = 2048;
      virtualisation.diskSize = 4096;

      clan.core.vars.generators = {
        nas-user-password-manu.files.htpasswd.path = "${htpasswd "manu"}";
        nas-user-password-roman.files.htpasswd.path = "${htpasswd "roman"}";
        porkbun-api.files = {
          apikey.path = "/dev/null";
          secretkey.path = "/dev/null";
        };
      };
      hyper.porkbunRecords.records = lib.mkForce { };
      # DNS-01: stays at its self-signed placeholder here
      systemd.services."acme-order-renew-roman.bruch-bu.de".enable = false;

      users.users.manu.isNormalUser = true;
      users.users.roman.isNormalUser = true;
      systemd.services.filebrowser-manu.enable = lib.mkForce false;
      systemd.services.filebrowser-roman.enable = lib.mkForce false;
      systemd.services.backend = backendUnit "127.0.0.1" 8500 "manu";
      services.nginx.virtualHosts."daten.roman.bruch-bu.de".locations."/".proxyPass =
        lib.mkForce
          nas.services.nginx.virtualHosts."daten.roman.bruch-bu.de".locations."/".proxyPass;

      # the slot's port rules, as nas has them; the slot itself is a machine
      # of its own here
      networking.domain = "test";
      networking.useNetworkd = true;
      networking.useDHCP = false;
      systemd.network.wait-online.enable = false;
      networking.interfaces.eth1.ipv4.addresses = lib.mkForce [ ];
      networking.interfaces.eth1.ipv6.addresses = lib.mkForce [ ];
      systemd.network.networks."40-br0".address = [ "192.168.20.2/24" ];
      networking.interfaces.eth2 = {
        ipv4.addresses = lib.mkForce [
          {
            address = "203.0.113.1";
            prefixLength = 24;
          }
        ];
        ipv6.addresses = lib.mkForce [
          {
            address = "2001:db8:2::1";
            prefixLength = 64;
          }
        ];
      };
      services.container-slots = {
        enable = true;
        uplink = "eth1";
        # the test driver's MAC for this node on vlan 1
        uplinkMac = "52:54:00:12:01:${
          lib.fixedWidthString 2 "0" (lib.toHexString config.virtualisation.test.nodeNumber)
        }";
        lanIPv4 = "192.168.20.0/24";
        ipv6Prefix = "fd99:a769:4eae:0";
        deployKeys = [ ];
        slots.roman = {
          inherit (nas.services.container-slots.slots.roman)
            id
            mode
            ipv4Address
            hostOnlyPorts
            ;
          autoStart = false;
        };
      };
      environment.systemPackages = [
        pkgs.curl
        pkgs.openssl
      ];
    };

  nodes.slot = {
    imports = [
      "${acmeTests}/client"
      (lan d.ipv4)
      hosts
    ];
    virtualisation.vlans = [ 1 ];
    networking.firewall.allowedTCPPorts = [
      80
      443
    ];
    networking.firewall.extraCommands = ''
      iptables -A nixos-fw -s 192.168.20.2 -p tcp --dport 8501 -j nixos-fw-accept
    '';
    systemd.services.backend = backendUnit d.ipv4 8501 "roman";
    services.nginx = {
      enable = true;
      virtualHosts = {
        "app.roman.bruch-bu.de" = {
          default = true;
          addSSL = true;
          enableACME = true;
          locations."/".return = "200 'slot app'";
        };
        "roman.bruch-bu.de" = {
          addSSL = true;
          enableACME = true;
          locations."/".return = "200 'slot front'";
        };
        "daten.roman.bruch-bu.de" = {
          forceSSL = true;
          enableACME = true;
          basicAuthFile = htpasswd "roman";
          locations."/".proxyPass = "http://${d.ipv4}:8501";
        };
      };
    };
    environment.systemPackages = [ pkgs.openssl ];
  };

  nodes.client = {
    virtualisation.vlans = [
      2
      1
    ];
    networking.interfaces.eth1 = {
      ipv4.addresses = lib.mkForce [
        {
          address = "203.0.113.10";
          prefixLength = 24;
        }
      ];
      ipv6.addresses = lib.mkForce [
        {
          address = "2001:db8:2::10";
          prefixLength = 64;
        }
      ];
    };
    networking.interfaces.eth2.ipv4.addresses = lib.mkForce [
      {
        address = "192.168.20.50";
        prefixLength = 24;
      }
    ];
    networking.hosts = lib.mkForce { "192.168.20.5" = [ "acme.test" ]; };
    environment.systemPackages = [
      pkgs.curl
      pkgs.openssl
      pkgs.netcat-openbsd
    ];
  };

  testScript =
    { nodes, ... }:
    let
      caCert = nodes.acme.test-support.acme.caCert;
    in
    ''
      V4 = "203.0.113.1"
      V6 = "[2001:db8:2::1]"
      SLOT_NAMES = ["roman.bruch-bu.de", "app.roman.bruch-bu.de", "daten.roman.bruch-bu.de"]
      NAS_NAMES = ["daten.manu.bruch-bu.de", "smokeping.bruch-bu.de"]

      def curl(name, path="/", opts="", to=V4, scheme="https"):
          return (f"curl -sS -m 60 --cacert /tmp/ca.pem --connect-to '::{to}:' {opts} "
                  f"{scheme}://{name}{path}")

      def fingerprint(node, name):
          return node.succeed(f"openssl x509 -noout -fingerprint -sha256 -in /var/lib/acme/{name}/cert.pem").strip()

      def shown(name, to=V4):
          return client.succeed(f"openssl s_client -connect {to}:443 -servername {name} </dev/null 2>/dev/null"
                                " | openssl x509 -noout -fingerprint -sha256").strip()

      def issued(node, name):
          node.wait_until_succeeds(f"openssl x509 -noout -issuer -in /var/lib/acme/{name}/cert.pem | grep -qi pebble", timeout=120)

      acme.start()
      acme.wait_for_unit("pebble.service")
      acme.wait_for_open_port(443)
      nas.start()
      nas.wait_for_unit("nginx.service")
      nas.wait_for_unit("container-slots-ports.service")
      slot.start()
      client.start()
      slot.wait_for_unit("nginx.service")
      slot.wait_for_unit("backend.service")
      nas.wait_for_unit("backend.service")
      client.wait_for_unit("multi-user.target")
      client.wait_until_succeeds("curl -sS --cacert ${caCert} https://acme.test:15000/roots/0 > /tmp/ca.pem && grep -q BEGIN /tmp/ca.pem", timeout=60)

      with subtest("nas gets and renews its own certificates"):
          for name in NAS_NAMES + ["daten.roman.bruch-bu.de"]:
              issued(nas, name)
          before = fingerprint(nas, "daten.roman.bruch-bu.de")
          nas.succeed("rm -r /var/lib/acme/.lego/daten.roman.bruch-bu.de")
          nas.succeed("systemctl start acme-order-renew-daten.roman.bruch-bu.de.service")
          assert fingerprint(nas, "daten.roman.bruch-bu.de") != before

      with subtest("the slot gets certificates for all of its names"):
          for name in SLOT_NAMES:
              slot.succeed(f"systemctl start acme-order-renew-{name}.service")
              issued(slot, name)

      with subtest("only the challenge path of daten goes on to the slot"):
          slot.succeed("mkdir -p /var/lib/acme/acme-challenge/.well-known/acme-challenge",
                       "echo from-the-slot > /var/lib/acme/acme-challenge/.well-known/acme-challenge/probe",
                       "chmod -R a+rX /var/lib/acme/acme-challenge")
          out = client.succeed(curl("daten.roman.bruch-bu.de", "/.well-known/acme-challenge/probe", scheme="http"))
          assert out == "from-the-slot\n", out
          # nas's own token wins
          nas.succeed("mkdir -p /var/lib/acme/acme-challenge/.well-known/acme-challenge",
                      "echo from-nas > /var/lib/acme/acme-challenge/.well-known/acme-challenge/probe",
                      "chmod -R a+rX /var/lib/acme/acme-challenge")
          out = client.succeed(curl("daten.roman.bruch-bu.de", "/.well-known/acme-challenge/probe", scheme="http"))
          assert out == "from-nas\n", out
          nas.succeed("rm /var/lib/acme/acme-challenge/.well-known/acme-challenge/probe")
          for path in ["/", "/.well-known/", "/.well-known/acme-challenge/../../x"]:
              out = client.succeed(curl("daten.roman.bruch-bu.de", path, "--path-as-is -o /dev/null -w '%{http_code} %{redirect_url}'", scheme="http"))
              assert out.startswith("301 https://daten.roman.bruch-bu.de/"), (path, out)
              out = client.succeed(curl("daten.roman.bruch-bu.de", path, "--path-as-is -o /dev/null -w '%{http_code}'"))
              assert out == "401", (path, out)

      with subtest("the slot's names end at nas"):
          for name in SLOT_NAMES:
              assert shown(name) != fingerprint(slot, name), name
          assert shown("daten.roman.bruch-bu.de") == fingerprint(nas, "daten.roman.bruch-bu.de")
          assert client.succeed(curl("roman.bruch-bu.de", opts="-k")) == "slot front"
          assert client.succeed(curl("app.roman.bruch-bu.de", opts="-k")) == "slot app"
          assert client.succeed(curl("daten.roman.bruch-bu.de", opts="-u roman:${password}")) == "files of roman\n"

      with subtest("the slot's port 80 answers for its names"):
          assert client.succeed(curl("roman.bruch-bu.de", scheme="http")) == "slot front"
          assert client.succeed(curl("app.roman.bruch-bu.de", scheme="http")) == "slot app"

      with subtest("the file browser's port: nas's nginx only"):
          nas.succeed("runuser -u nginx -- curl -sS -m 5 http://${d.ipv4}:8501/")
          nas.fail("curl -sS -m 5 http://${d.ipv4}:8501/")
          client.fail("curl -sS -m 5 http://${d.ipv4}:8501/")

      def own_sites():
          for to in (V4, V6):
              for name in NAS_NAMES:
                  assert shown(name, to) == fingerprint(nas, name), (name, to)
              out = client.succeed(curl("daten.manu.bruch-bu.de", opts="-o /dev/null -w '%{http_code} %{http_version}'", to=to))
              assert out == "401 2", out
              assert client.succeed(curl("daten.manu.bruch-bu.de", opts="-u manu:${password}", to=to)) == "files of manu\n"
              out = client.succeed(curl("smokeping.bruch-bu.de", "/smokeping.fcgi", "--fail", to=to))
              assert "Network Latency Grapher" in out, out

      with subtest("nas's own sites: certificate, HTTP/2, login"):
          own_sites()

      with subtest("a large upload and a websocket"):
          client.succeed("head -c 300M /dev/urandom > /tmp/big")
          want = client.succeed("sha256sum < /tmp/big").split()[0]
          got = client.succeed(curl("daten.manu.bruch-bu.de", "/up", "-u manu:${password} --data-binary @/tmp/big")).strip()
          assert got == want, (got, want)
          out = client.succeed(f"${websocket} daten.manu.bruch-bu.de {V4} /tmp/ca.pem manu:${password}").splitlines()
          assert out == ["HTTP/1.1 101 Switching Protocols", "echo me"], out

      with subtest("nas sees the client's address, not one it claims"):
          nas.succeed("truncate -s 0 /var/log/nginx/access.log")
          client.succeed(curl("smokeping.bruch-bu.de", "/v4", "-o /dev/null"))
          client.succeed(curl("smokeping.bruch-bu.de", "/v6", "-o /dev/null", to=V6))
          client.execute(f"printf 'PROXY TCP4 198.51.100.66 {V4} 1 443\\r\\n' | timeout 5 nc {V4} 443")
          client.succeed(f"curl -sS -m 10 -k --haproxy-clientip 198.51.100.66 --connect-to '::{V4}:' https://smokeping.bruch-bu.de/fake -o /dev/null || true")
          lines = [line.split() for line in nas.succeed("cat /var/log/nginx/access.log").splitlines()]
          assert [w[0] for w in lines if "/v4" in w] == ["203.0.113.10"], lines
          assert [w[0] for w in lines if "/v6" in w] == ["2001:db8:2::10"], lines
          # refused: no address was believed, nothing was served
          assert "198.51.100.66" not in [w[0] for w in lines], lines
          assert not [w for w in lines if "/fake" in w], lines

      with subtest("the real nas's config passes nginx -t, reload and crash recover"):
          nas.succeed("${nas.systemd.services.nginx.serviceConfig.ExecStart} -t")
          nas.succeed("systemctl reload nginx.service")
          own_sites()
          nas.succeed("systemctl kill -s KILL nginx.service")
          nas.wait_until_succeeds("systemctl is-active nginx.service", timeout=60)
          own_sites()
    '';
}
