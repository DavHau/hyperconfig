# A shutdown does not wait for metrics, and zerotier-one stops cleanly.
# `edi` is the ZeroTier network's controller and root and takes Alloy's
# pushes, `sgp` runs sgp's own Alloy unit and configuration and its
# zerotier-one, with as many managed routes as the fleet's machines have:
#   - zerotier-one is through well within its unit's 5 s and does not abort
#     when its control plane's threads leave first (forced with a preloaded
#     shutdown(2) that returns late; by itself it is a race);
#   - at a shutdown Alloy stops before the mesh, and the line logged just
#     before it arrives;
#   - with edi away, Alloy is killed after seconds and leaves no failed unit.
# Time limits leave room for a slow disk: a killed Alloy may be in an fsync.
{
  pkgs,
  # sgp's evaluated configuration
  sgp,
  controller,
}:
let
  inherit (pkgs) lib;
  alloy = sgp.systemd.services.alloy;

  zt = package: {
    networking.useNetworkd = true;
    networking.useDHCP = false;
    networking.firewall.enable = false;
    services.zerotierone = {
      enable = true;
      inherit package;
    };
    environment.systemPackages = [
      pkgs.curl
      pkgs.jq
    ];
  };

  # Sent just before the shutdown. The pushes are snappy-compressed, which
  # leaves a string without repetitions as it is.
  marker = "q7x9zk3vw5";

  # Answers every push, prints its path and whether the marker is in it.
  sink = pkgs.writeText "sink.py" ''
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
    import socket


    class Sink(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def do_POST(self):
            body = self.rfile.read(int(self.headers["Content-Length"]))
            print("push", self.path, flush=True)
            if b"${marker}" in body:
                print("marker", flush=True)
            self.send_response(204)
            self.end_headers()

        def log_message(self, *args):
            pass


    class Server(ThreadingHTTPServer):
        address_family = socket.AF_INET


    Server(("0.0.0.0", 80), Sink).serve_forever()
  '';

  # The other threads get to run between shutdown(2) and what follows it.
  late = pkgs.runCommandCC "late-shutdown.so" { } ''
    $CC -shared -fPIC -o $out ${pkgs.writeText "late.c" ''
      #define _GNU_SOURCE
      #include <dlfcn.h>
      #include <unistd.h>
      int shutdown(int fd, int how) {
        int (*real)(int, int) = dlsym(RTLD_NEXT, "shutdown");
        int r = real(fd, how);
        usleep(300000);
        return r;
      }
    ''} -ldl
  '';
in
pkgs.testers.runNixOSTest {
  name = "clean-stop";
  globalTimeout = 1200;

  nodes.edi = {
    imports = [ (zt controller) ];
    systemd.services.sink = {
      wantedBy = [ "multi-user.target" ];
      serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 ${sink}";
    };
  };

  nodes.sgp = {
    imports = [ (zt sgp.services.zerotierone.package) ];
    networking.hosts."10.99.0.1" = [ "edi.d" ];
    # the pushes' logins
    environment.etc."test-password".text = "x";
    services.alloy.enable = true;
    environment.etc."alloy/config.alloy".source = sgp.environment.etc."alloy/config.alloy".source;
    systemd.services.alloy = {
      # the mesh daemons that run here
      after = lib.intersectLists alloy.after [
        "network.target"
        "zerotierone.service"
      ];
      serviceConfig = lib.mapAttrs (_: lib.mkForce) (
        lib.getAttrs (lib.intersectLists (lib.attrNames alloy.serviceConfig) [
          "ExecStart"
          "ExecStop"
          "SuccessExitStatus"
          "TimeoutStopSec"
        ]) alloy.serviceConfig
        // {
          LoadCredential = [
            "mimir-auth-password:/etc/test-password"
            "loki-auth-password:/etc/test-password"
          ];
        }
      );
    };
    virtualisation.cores = 2;
  };

  testScript =
    { nodes, ... }:
    ''
      import json
      import re

      HOME = "/var/lib/zerotier-one"
      EDI = "${nodes.edi.networking.primaryIPAddress}"
      start_all()
      for m in (edi, sgp):
          m.wait_for_unit("zerotierone.service")
          m.wait_until_succeeds("zerotier-cli info", timeout=60)
      node = edi.succeed(f"cut -d: -f1 {HOME}/identity.public").strip()
      net = node + "abcdef"

      with subtest("a ZeroTier network with routes, edi reached through it"):
          # no internet, so edi is also the root ("moon")
          edi.succeed(
              f"cd {HOME} && zerotier-idtool initmoon identity.public"
              f" | jq '.roots[0].stableEndpoints = [\"{EDI}/9993\"]' > moon.json"
              " && zerotier-idtool genmoon moon.json && mkdir -p moons.d && mv 000000*.moon moons.d/"
          )
          moon = edi.succeed(f"base64 -w0 {HOME}/moons.d/*.moon").strip()
          edi.succeed("systemctl restart zerotierone")
          sgp.succeed(
              f"mkdir -p {HOME}/moons.d && base64 -d <<< '{moon}' > {HOME}/moons.d/000000{node}.moon",
              "systemctl restart zerotierone",
          )
          conf = {
              "private": False,
              "v4AssignMode": {"zt": True},
              "ipAssignmentPools": [{"ipRangeStart": "10.99.0.10", "ipRangeEnd": "10.99.0.99"}],
              "routes": [{"target": "10.99.0.0/24"}]
              + [{"target": f"10.77.{i}.0/24", "via": "10.99.0.200"} for i in range(4)],
          }
          edi.wait_until_succeeds("zerotier-cli info", timeout=60)
          edi.succeed(
              f"curl -sSf -H \"X-ZT1-Auth: $(cat {HOME}/authtoken.secret)\" -d '{json.dumps(conf)}'"
              f" http://127.0.0.1:9993/controller/network/{net}"
          )
          for m in (edi, sgp):
              m.wait_until_succeeds(f"zerotier-cli join {net}", timeout=60)
              m.wait_until_succeeds("zerotier-cli listnetworks | grep ' OK '", timeout=180)
          dev = edi.succeed("zerotier-cli -j listnetworks | jq -r '.[0].portDeviceName'").strip()
          edi.succeed(f"ip addr add 10.99.0.1/24 dev {dev}")

      def connected():
          sgp.wait_until_succeeds("test $(ip route | grep -c 'via 10.99.0.200') = 4", timeout=120)
          sgp.wait_until_succeeds("ping -c1 -W1 10.99.0.1", timeout=120)

      def stop(unit):
          """Seconds the stop took, and how it ended."""
          out = sgp.succeed(
              f"s=$(date +%s%N); systemctl stop {unit}; e=$(date +%s%N);"
              f" echo $(( (e - s) / 1000000 )) $(systemctl show -P Result {unit})"
          ).split()
          print(unit, out)
          return int(out[0]) / 1000, out[1]

      def pushed(what):
          return int(edi.succeed(f"journalctl -u sink -o cat | grep -c 'push /{what}/' || true"))

      def more(what):
          n = pushed(what)
          edi.wait_until_succeeds(f"test $(journalctl -u sink -o cat | grep -c 'push /{what}/') -gt {n}", timeout=90)

      def say(what="hello"):
          """A log line of a unit whose lines Alloy sends."""
          sgp.succeed(f"systemd-run --wait --collect --unit=resolved echo {what}")

      connected()
      sgp.wait_for_unit("alloy.service")
      with subtest("Alloy reaches edi through the network"):
          more("mimir")
          say()
          more("loki")

      with subtest("at a shutdown Alloy stops before the mesh and sends the last line"):
          # read by Alloy at once, sent after its batch_wait of 1 s or at the stop
          sgp.succeed("sync")
          say("${marker}")
          sgp.succeed("sleep 0.5")
          sgp.shutdown()
          # before sgp is back, which could send it late
          edi.succeed("journalctl -u sink -o cat | grep -x marker")
          sgp.start()
          sgp.wait_for_unit("multi-user.target")
          entries = [
              json.loads(line)
              for line in sgp.succeed(
                  "journalctl -b -1 -o json --output-fields=MESSAGE,_SYSTEMD_UNIT,UNIT -u alloy -u zerotierone"
              ).splitlines()
          ]
          at = {}
          for e in entries:
              if isinstance(e.get("MESSAGE"), str) and re.match("(Stopping|Stopped) ", e["MESSAGE"]):
                  at[e["MESSAGE"].split()[0] + " " + e["UNIT"]] = int(e["__REALTIME_TIMESTAMP"]) / 1e6
          print(at)
          assert at["Stopped alloy.service"] <= at["Stopping zerotierone.service"], at
          sgp.fail("journalctl -b -1 -u alloy -o cat | grep -iE 'failed to flush|context canceled'")

      connected()
      with subtest("edi away: Alloy gives up after seconds, no failed unit"):
          sgp.wait_for_unit("alloy.service")
          more("mimir")
          edi.succeed("systemctl kill -s STOP sink")
          # a scrape's samples and some log lines on their way
          sgp.succeed("sleep 20")
          say()
          took, result = stop("alloy")
          assert took < 30, took
          assert result == "success", result
          began, killed = (
              float(sgp.succeed(f"journalctl -b -u alloy -o short-unix | grep '{text}' | tail -1").split()[0])
              for text in ("Stopping alloy.service", "alloy-stop: not finished after")
          )
          assert killed - began < 8, killed - began
          sgp.fail("systemctl is-failed alloy")
          edi.succeed("systemctl kill -s CONT sink")
          sgp.succeed("systemctl start alloy")
          more("mimir")

      with subtest("zerotier-one stops at once with managed routes"):
          for _ in range(3):
              connected()
              took, result = stop("zerotierone")
              assert (took < 3, result) == (True, "success"), (took, result)
              sgp.succeed("systemctl start zerotierone")

      with subtest("zerotier-one doesn't abort when its threads leave first"):
          connected()
          sgp.succeed(
              "mkdir -p /run/systemd/system/zerotierone.service.d",
              "printf '[Service]\\nEnvironment=LD_PRELOAD=${late}\\n' > /run/systemd/system/zerotierone.service.d/late.conf",
              "systemctl daemon-reload",
              "systemctl restart zerotierone",
          )
          connected()
          sgp.succeed("grep -q late-shutdown.so /proc/$(systemctl show -P MainPID zerotierone)/maps")
          took, result = stop("zerotierone")
          sgp.fail("journalctl -b -u zerotierone -o cat | grep 'terminate called'")
          assert result == "success", result
    '';
}
