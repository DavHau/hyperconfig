# ./default.nix with two instances on one host (dave for the infra agent, roman
# for a space) and a stand-in for the app that speaks its protocol; the "adbd"
# behind it echoes. The app itself: ./e2e. Covers: no key, an unknown key, a
# phone approved at the other instance get nothing and use up nothing; each
# server has its own certificate; no other account, and not the other instance's
# user, opens a socket or reads the state; many connections at once, each with
# its own bytes; a phone that vanishes is noticed and its adb connections end;
# one that has 5555 closed is left alone; revoking cuts; the daemon and nginx restart; the APK
# carries this host's certificate; root's adb server leaves a USB device alone; the infra agent is handed only its own phone. How a
# space gets the sockets: ./space-test.nix.
# unstamped: packages.phone-adb-apk.
{ pkgs, unstamped }:
let
  inherit (pkgs) lib;
  tlsFor =
    name:
    pkgs.runCommand "tls-${name}" { nativeBuildInputs = [ pkgs.openssl ]; } ''
      mkdir $out
      openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 -subj /CN=${name} \
        -keyout $out/key.pem -out $out/cert.pem
    '';
  certs = lib.genAttrs [
    "dave"
    "roman"
    "phone"
    "phone2"
  ] tlsFor;
in
pkgs.testers.runNixOSTest {
  name = "phone-adb";
  node.specialArgs.inputs.self.packages.${pkgs.stdenv.hostPlatform.system}.phone-adb-apk = unstamped;

  nodes.som =
    { lib, config, ... }:
    {
      imports = [
        ./default.nix
        ../infra-space/test-clan-stub.nix
      ];
      # Stand-ins for what ./default.nix sets or reads elsewhere.
      options = {
        hyper.infraSpace.agentTools.sockets = lib.mkOption { type = lib.types.anything; };
        hyper.spaces = lib.mkOption { type = lib.types.anything; };
        hyper.porkbunRecords.records = lib.mkOption { type = lib.types.anything; };
        networking.publicIPv6 = lib.mkOption {
          default = {
            interface = "eth0";
            token = "::1";
          };
        };
        services.hyperhermes.exposure.publicIPv4 = lib.mkOption { default = "192.0.2.1"; };
        services.hyperhermes.androidApps.apps = lib.mkOption {
          type = lib.types.attrsOf lib.types.package;
        };
      };
      config = {
        clan.core.vars.generators = lib.genAttrs' [ "dave" "roman" ] (
          n:
          lib.nameValuePair "phone-adb-${n}-tls" {
            files."cert.pem" = {
              path = "${certs.${n}}/cert.pem";
              value = builtins.readFile "${certs.${n}}/cert.pem";
            };
            files."key.pem".path = "${certs.${n}}/key.pem";
          }
        );
        hyper.phoneAdb.instances = {
          dave = {
            uid = 1244;
            host = "phone.test";
          };
          roman = {
            uid = 1299;
            host = "phone-roman.test";
            space = {
              name = "his";
              user = "t-infra";
            };
          };
        };
        services.nginx.enable = true;
        environment.etc."apks".source = pkgs.linkFarm "apks" config.services.hyperhermes.androidApps.apps;
        environment.systemPackages = [
          pkgs.python3
          pkgs.unzip
          pkgs.android-tools
          pkgs.strace
        ];
        users.users.other.isNormalUser = true;
        # a USB device inside the VM
        boot.kernelModules = [
          "dummy_hcd"
          "g_ffs"
        ];
        virtualisation.memorySize = 2048;
      };
    };

  testScript =
    { nodes, ... }:
    assert lib.all (s: lib.hasPrefix "/run/phone-adb-dave/" s.hostSocket) (
      lib.attrValues nodes.som.hyper.infraSpace.agentTools.sockets
    );
    ''
      import json

      CERT = {"dave": "${certs.dave}/cert.pem", "roman": "${certs.roman}/cert.pem"}
      HOST = {"dave": "phone.test", "roman": "phone-roman.test"}
      PHONE = {"phone": "${certs.phone}", "phone2": "${certs.phone2}"}
      runs = 0

      def status(who):
          return json.loads(som.succeed(f"phoneadb-{who} status"))

      def start(who, phone="phone", *more, server=None):
          global runs
          runs += 1
          unit = f"phone{runs}"
          som.succeed(f"systemd-run --collect --unit={unit} -p StandardOutput=file:/tmp/{unit} -- python3 ${./test-phone.py} {HOST[who]} {PHONE[phone]} {CERT[server or who]} {' '.join(more)}".replace("-- python3", "-- /run/current-system/sw/bin/python3"))
          return unit

      def said(unit, what):
          som.wait_until_succeeds(f"grep -qx {what} /tmp/{unit}", timeout=30)

      def echo(who):
          som.succeed(f"python3 ${./test-echo.py} /run/phone-adb-{who}/adb/adb.sock")

      som.wait_for_unit("multi-user.target")
      for who in HOST:
          som.wait_for_unit(f"phone-adb-{who}.service")

      with subtest("strangers"):
          for who in HOST:
              url = f"--resolve {HOST[who]}:443:127.0.0.1 https://{HOST[who]}/v1/control"
              assert som.succeed(f"curl -sk -o /dev/null -w '%{{http_code}}' {url}") == "403"
              assert som.succeed(f"curl -sk -H 'X-Client-Cert: x' -o /dev/null -w '%{{http_code}}' {url}") == "403"
              said(start(who), 403)
          s = status("dave")
          assert not s["connected"] and not s["approved"] and len(s["pending"]) == 1, s
          key = next(iter(s["pending"]))
          # Silent ones do not keep the phone out for longer than the time for a request's head.
          som.succeed("systemd-run --collect --unit=flood -- /run/current-system/sw/bin/python3 -c 'import socket,time; a=[socket.socket(socket.AF_UNIX) for _ in range(100)]; [s.connect(\"/run/phone-adb-dave/phone/phone.sock\") for s in a]; time.sleep(600)'")

      with subtest("approved at one is a stranger at the other"):
          assert "error" in som.fail(f"phoneadb-dave approve {key[:8]}")
          som.succeed(f"phoneadb-dave approve {key[:16]} mine")
          som.succeed("sleep 16")
          u = start("dave")
          said(u, "up")
          said(start("roman"), 403)
          s = status("dave")
          assert s["connected"] and s["adb"] and s["phone"]["lastRecovery"]["text"] == "a b [2J" and "evil" not in s["phone"], s
          assert not status("roman")["approved"]
          som.succeed("systemctl stop flood")

      with subtest("the app of one refuses the server of the other"):
          som.fail(f"cmp {CERT['dave']} {CERT['roman']}")
          wrong = start("dave", server="roman")
          som.wait_until_fails(f"systemctl is-active {wrong}", timeout=30)
          som.succeed(f"grep -q CERTIFICATE_VERIFY_FAILED /tmp/{wrong}")
          for who in HOST:
              stamp = json.loads(som.succeed(f"unzip -p /etc/apks/phone-adb-{who}/phone-adb-{who}-*-unsigned.apk assets/phone-adb.json"))
              assert stamp["host"] == HOST[who] and stamp["certificates"] == [som.succeed(f"cat {CERT[who]}")], stamp

      with subtest("bytes"):
          echo("dave")
          som.wait_until_succeeds("phoneadb-dave status | grep -q '\"adbConnections\": 0'", timeout=30)

      with subtest("who gets in"):
          for account in ("other", "phone-adb-roman", "nginx"):
              for path in ("control/control.sock", "adb/adb.sock"):
                  som.fail(f"runuser -u {account} -- curl -sS --max-time 5 --unix-socket /run/phone-adb-dave/{path} http://x/ 2>&1 | grep -v 'ermission denied\\|Could not connect'")
              som.fail(f"runuser -u {account} -- ls /run/phone-adb-dave/adb /var/lib/phone-adb-dave")
              som.fail(f"runuser -u {account} -- python3 ${./test-echo.py} /run/phone-adb-dave/adb/adb.sock")
          som.succeed("runuser -u phone-adb-dave -- python3 ${./test-echo.py} /run/phone-adb-dave/adb/adb.sock")
          som.fail("runuser -u other -- ls /run/phone-adb-dave/phone")
          assert som.succeed("stat -c %a /var/lib/phone-adb-dave/phones.json").strip() == "600"
          # Root's adb server: running, and not on a port.
          som.execute("timeout 60 phoneadb-dave connect")  # to an echo: adb may even believe it
          som.succeed("test -S /run/phone-adb-dave/root/adb-server.sock")
          listening = som.succeed("ss -Hltn")
          assert ":443 " in listening and ":5037 " not in listening, listening
          som.succeed("phoneadb-dave adb kill-server")

      with subtest("root's adb server serves the tunnel and never looks at USB"):
          SERVER = "/run/phone-adb-dave/root/adb-server.sock"
          sh = "/run/current-system/sw/bin"

          def traced(unit, cmd):
              """Every file that the command and the adb server it starts open, from the first moment."""
              som.succeed(f"systemd-run --collect --unit={unit} -E HOME=/root -p StandardOutput=file:/tmp/{unit}.out {sh}/strace -f -e trace=open,openat -o /tmp/{unit} {sh}/{cmd}")

          def claimed():
              return som.execute("readlink /sys/bus/usb/devices/*:1.0/driver | grep -q usbfs")[0] == 0

          def server_files():
              pid = som.succeed("pgrep -fx 'adb -L localfilesystem:/run/phone-adb-dave/root/adb-server.sock fork-server server --reply-fd [0-9]+'").strip()
              return som.succeed(f"ls -l /proc/{pid}/fd")

          som.succeed("mkdir /run/ffs && mount -t functionfs adb /run/ffs")
          som.succeed(f"systemd-run --collect --unit=gadget {sh}/python3 ${./test-usb-gadget.py} /run/ffs")
          som.wait_until_succeeds("grep -qx 42 /sys/bus/usb/devices/*/bInterfaceSubClass", timeout=30)

          # the control: a server as earlier versions started it takes the device
          traced("old", f"adb -L localfilesystem:{SERVER} server nodaemon")
          som.wait_until_succeeds("readlink /sys/bus/usb/devices/*:1.0/driver | grep -q usbfs", timeout=30)
          som.succeed("grep -q /dev/bus/usb /tmp/old")

          # a deploy restarts the service, and that server is gone
          som.succeed("systemctl restart phone-adb-dave")
          som.wait_until_fails("systemctl is-active old", timeout=15)
          assert not claimed()

          u = start("dave", "phone", "adbd")
          said(u, "up")
          traced("new", "phoneadb-dave connect")
          som.wait_until_succeeds("grep -qx localfilesystem:/run/phone-adb-dave/adb/adb.sock /tmp/new.out", timeout=60)
          for _ in range(2):
              assert "ran shell:echo hi" in som.succeed("phoneadb-dave adb shell echo hi")
              assert "usb" not in server_files()
              assert som.succeed("phoneadb-dave adb devices").split()[4:] == ["localfilesystem:/run/phone-adb-dave/adb/adb.sock", "device"]
              # the next client starts one by itself
              som.succeed("phoneadb-dave adb kill-server", "phoneadb-dave connect")
          som.succeed("grep -q adbkey /tmp/new")  # the trace saw the server
          som.fail("grep /dev/bus/usb /tmp/new")
          assert not claimed()
          som.succeed("phoneadb-dave adb kill-server", "systemctl stop gadget")
          u = start("dave")
          said(u, "up")

      with subtest("a phone that vanishes"):
          som.succeed("systemd-run --collect --unit=user -- /run/current-system/sw/bin/python3 -c 'import socket; s=socket.socket(socket.AF_UNIX); s.connect(\"/run/phone-adb-dave/adb/adb.sock\"); s.send(b\"x\"); s.recv(1); s.recv(1)'")
          som.wait_until_succeeds("phoneadb-dave status | grep -q '\"adbConnections\": 1'", timeout=30)
          som.succeed(f"systemctl kill -s STOP {u}")
          assert not status("dave")["connected"]
          som.wait_until_fails("systemctl is-active user", timeout=15)
          som.succeed(f"systemctl kill -s KILL {u}")
          som.fail("timeout 20 python3 ${./test-echo.py} /run/phone-adb-dave/adb/adb.sock")

      with subtest("5555 closed: the phone is left alone"):
          u = start("dave", "phone", "closed")
          said(u, "up")
          som.wait_until_succeeds("phoneadb-dave status | grep -q '\"connected\": true'", timeout=30)
          assert not status("dave")["adb"]
          som.fail("timeout 20 python3 ${./test-echo.py} /run/phone-adb-dave/adb/adb.sock")
          som.fail(f"grep -q open /tmp/{u}")

      with subtest("a newer connection of the same phone counts, another phone takes over"):
          u = start("dave")
          said(u, "up")
          echo("dave")
          said(start("dave", "phone2"), 403)
          other = next(iter(status("dave")["pending"]))
          som.succeed(f"phoneadb-dave approve {other}")
          two = start("dave", "phone2")
          said(two, "up")
          said(u, "replaced")
          echo("dave")

      with subtest("revoked"):
          som.succeed(f"phoneadb-dave revoke {other[:16]}")
          som.wait_until_fails(f"systemctl is-active {two}", timeout=15)
          assert not status("dave")["connected"]
          said(start("dave", "phone2"), 403)

      with subtest("restarts"):
          som.succeed("systemctl restart phone-adb-dave nginx")
          said(start("dave"), "up")
          echo("dave")
          for who in HOST:
              som.succeed(f"systemctl show -p Result phone-adb-{who} | grep -q success")
          som.fail("journalctl -u 'phone-adb-*' | grep -E 'Traceback|never retrieved'")
    '';
}
