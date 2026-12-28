# VM test (check tv-pointer-chain): the watch's pointer through every unit as
# deployed, from the phone's TLS connection to adb on the TV:
#
#   phone (a script) -> nginx -> pebble-link -> ./front.nix (som)
#     -> IPv6 -> ./default.nix (cm-pi) -> ./fake_adbd.py (the TV)
#
# The unit tests replace what lies between two programs; what only the units
# say (addresses, credentials, IPAddressAllow, sockets' owners) is seen here.
# The mesh interface is a plain network called ygg.
{ pkgs }:
let
  inherit (pkgs) lib;
  python = pkgs.python3.withPackages (ps: [ ps.aiohttp ]);
  token = "0123456789abcdef0123456789abcdef";
  address = {
    cm-pi = "fd00:1::1";
    som = "fd00:1::2";
    tv = "fd00:1::3";
  };
  # The mesh: a network of its own beside the test's usual one (eth1, IPv4)
  mesh = machine: {
    virtualisation.vlans = [ 1 ]; # an interface of our own takes the default away
    virtualisation.interfaces.ygg.vlan = 2;
    networking.useDHCP = false;
    networking.interfaces.ygg.ipv6.addresses = [
      {
        address = address.${machine};
        prefixLength = 64;
      }
    ];
  };
  tls = pkgs.runCommand "tls" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    mkdir $out
    for n in link phone; do
      openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 36500 \
        -subj /CN=$n -keyout $out/$n-key.pem -out $out/$n.pem
    done
    openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out $out/adbkey
  '';
  # Only named by the units: the phone app and the TV's bytecode are not built
  app = pkgs.runCommand "app" {
    pname = "pebble-link";
    version = "1";
    passthru = {
      apk = "app.apk";
      versionCode = 1;
      base = pkgs.emptyDirectory;
    };
  } "mkdir $out";
  dex = pkgs.runCommand "dex" { } "mkdir $out; echo dex > $out/classes.dex";
  phone = pkgs.writeText "phone.py" ''
    """One session of the watch, as the phone app carries it. Prints the answers; exit 3: refused with that status."""
    import asyncio, ssl, struct, sys
    import aiohttp

    async def main():
        tls = ssl.create_default_context(cafile="${tls}/link.pem")
        tls.check_hostname = False
        tls.load_cert_chain("${tls}/phone.pem", "${tls}/phone-key.pem")
        async with aiohttp.ClientSession() as http:
            try:
                ws = await http.ws_connect("https://watch.test/v1/pointer", ssl=tls)
            except aiohttp.WSServerHandshakeError as e:
                print("refused", e.status)
                sys.exit(3)
            await ws.send_bytes(b"\x01\x07\x01")
            for want in (b"\x81\x07\x01", b"\x81\x07\x02", b"\x83\x07\x01", b"\x84\x07\x01"):  # connecting, ready, a film plays, arrow keys
                got = (await asyncio.wait_for(ws.receive(), 30)).data
                assert got == want, (got, want)
            await ws.send_bytes(struct.pack("<BBIHH", 2, 7, 5, 10, 20))
            await ws.send_bytes(struct.pack("<BBIBB", 5, 7, 6, 4, 1))
            got = (await asyncio.wait_for(ws.receive(), 30)).data
            assert got == b"\x82\x07\x04\x00", got
            await ws.send_bytes(b"\x06\x07")
            print("done")

    asyncio.run(main())
  '';
  # What the two machines get from clan
  common = {
    imports = [ ../../infra-space/test-clan-stub.nix ];
    options.clan.core.settings = lib.mkOption { type = lib.types.anything; };
    config = {
      clan.core.settings.directory = "/unused";
      environment.etc."test-vars/tv-pointer-token/token".text = token;
    };
  };
in
pkgs.testers.runNixOSTest {
  name = "tv-pointer-chain";
  globalTimeout = 600;

  node.specialArgs.inputs = {
    clan-core.clanLib.getPublicValue = { machine, ... }: address.${machine} + "\n";
    self.packages.${pkgs.stdenv.hostPlatform.system} = {
      pebble-link-apk = app;
      tv-pointer-dex = dex;
    };
  };

  nodes.cmpi =
    { nodes, ... }:
    {
      imports = [
        common
        (mesh "cm-pi")
        ../default.nix
        ./default.nix
      ];
      hyper.tvRemote.host = nodes.tv.networking.primaryIPAddress;
      environment.etc."test-vars/tv-remote-adbkey/key".source = "${tls}/adbkey";
    };

  nodes.som = {
    imports = [
      common
      (mesh "som")
      ../../pebble-link
      ../../fleet-deploy-guard
      ./front.nix
    ];
    # Stand-ins for what pebble-link sets or reads elsewhere
    options = {
      hyper.infraSpace.agentTools.sockets = lib.mkOption { type = lib.types.anything; };
      hyper.porkbunRecords.records = lib.mkOption { type = lib.types.anything; };
      hyper.spaces = lib.mkOption { type = lib.types.anything; };
      services.hyperhermes = lib.mkOption { type = lib.types.anything; };
      networking.publicIPv6 = lib.mkOption {
        default = {
          interface = "eth0";
          token = "::1";
        };
      };
    };
    config = {
      services.hyperhermes = {
        exposure.publicIPv4 = "192.0.2.1";
        androidApps.releasesDir = "/var/lib/android-releases";
      };
      clan.core.vars.generators.pebble-link-tls.files = {
        "cert.pem" = {
          path = "${tls}/link.pem";
          value = "test";
        };
        "key.pem".path = "${tls}/link-key.pem";
      };
      hyper.fleetDeployGuard.remote = "git://127.0.0.1/repo";
      hyper.pebbleLink.instances.dave = {
        id = "pebble-link";
        uid = 1239;
        host = "watch.test";
        release.signer = lib.fileContents ../../pebble-link/release/test-key.sha256;
      };
      services.nginx.enable = true;
      users.users.infra = {
        isSystemUser = true;
        group = "infra";
      };
      users.groups.infra = { };
      networking.hosts."127.0.0.1" = [ "watch.test" ];
      environment.systemPackages = [ python ];
      virtualisation.memorySize = 2048;
    };
  };

  nodes.tv = {
    imports = [ (mesh "tv") ];
    networking.firewall.enable = false;
    systemd.services.tv = {
      wantedBy = [ "multi-user.target" ];
      serviceConfig.ExecStart = "${python}/bin/python3 ${./fake_adbd.py} 5555 /tmp/tv 0.0.0.0";
    };
    # answers while the screen is on
    systemd.services.screen = {
      wantedBy = [ "multi-user.target" ];
      serviceConfig.ExecStart = "${pkgs.socat}/bin/socat TCP-LISTEN:6466,fork,reuseaddr SYSTEM:true";
    };
  };

  testScript = ''
    import json

    start_all()
    tv.wait_for_open_port(5555)
    tv.wait_for_open_port(6466)
    cmpi.wait_for_unit("tv-pointer.service")
    cmpi.wait_until_succeeds("ss -ltn | grep -q :${toString (import ./port.nix)}")
    som.wait_for_unit("pebble-link.service")
    som.wait_for_unit("nginx.service")
    som.wait_until_succeeds("ping -c1 -W1 ${address.cm-pi}", 60)
    tv.wait_until_succeeds("ping -c1 -W1 ${address.cm-pi}", 60)

    with subtest("a phone nobody approved gets nothing"):
        code, out = som.execute("python3 ${phone}")
        assert (code, out.strip()) == (3, "refused 403"), (code, out)
        assert tv.execute("test -s /tmp/tv")[0] != 0, tv.succeed("cat /tmp/tv")

    def hops():
        """Where it got stuck: each machine's units, sockets and firewall."""
        for m in (som, cmpi):
            print(m.execute("journalctl -u pebble-link -u tv-pointer-front -u tv-pointer --no-pager | tail -n 30; ss -tanp; ip -6 addr; ip -6 route; ip6tables -vnL 2>&1 | head -n 60; dmesg | tail -n 15")[1])
        print(som.execute("curl -sv --max-time 10 --unix-socket /run/tv-pointer.sock http://x/v1/pointer 2>&1")[1])

    with subtest("nobody but som reaches the bridge"):
        ask = "curl -s -o /dev/null -w '%{http_code}' --max-time 10 http://[${address.cm-pi}]:${toString (import ./port.nix)}/v1/pointer"
        code, out = som.execute(ask)
        if out != "403":
            hops()
        assert out == "403", f"som itself is let through, without the token refused: {code} {out}"
        assert tv.execute(ask)[0] == 28, "another machine got an answer"

    with subtest("the approved one moves the arrow and presses a key"):
        (key,) = json.loads(som.succeed("pebblectl devices"))["pending"]
        som.succeed(f"pebblectl approve {key}")
        code, out = som.execute("python3 ${phone} 2>&1")
        if code != 0:
            hops()
        assert code == 0, out
        tv.wait_until_succeeds("grep -q END /tmp/tv", 30)
        told = [l.split(" ", 1)[1] for l in tv.succeed("cat /tmp/tv").splitlines()]
        assert told == ["PUSH /data/local/tmp/tv-pointer.dex", "START", "p 10 20", "k 4 back", "END"], told
  '';
}
