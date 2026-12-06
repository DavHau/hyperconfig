# ./ollama.nix's loopback gate (`hyper.ollama.allowedUsers`) and som's
# Alloy gate (./monitoring-client.nix `uiUsers`, its nftables table taken
# verbatim from som's config): root and the allowed account reach the
# port, another account gets a reset, on 127.0.0.1 and ::1.
{
  pkgs,
  alloyGate,
}:
pkgs.testers.runNixOSTest {
  name = "ollama-loopback-gate";
  nodes.machine =
    { lib, ... }:
    {
      imports = [ ./ollama.nix ];
      # the CPU build (the vulkan one needs nothing more here, but is big)
      services.ollama.package = lib.mkForce pkgs.ollama;
      services.ollama.host = "[::]";
      hyper.ollama.allowedUsers = [ "alice" ];
      users.users.alice = {
        isNormalUser = true;
        uid = 1100;
      };
      users.users.mallory = {
        isNormalUser = true;
        uid = 1101;
      };
      networking.nftables.tables.alloy-gate = {
        family = "inet";
        content = alloyGate;
      };
      # stands in for Alloy's HTTP server
      systemd.services.fake-alloy = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.DynamicUser = true;
        serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 -m http.server --bind :: 12345";
      };
      virtualisation.memorySize = 2048;
    };

  testScript = ''
    machine.wait_for_unit("ollama.service")
    machine.wait_for_unit("fake-alloy.service")
    machine.wait_for_open_port(11434)
    machine.wait_for_open_port(12345)

    def curl(user, url):
        return f"runuser -u {user} -- curl -sf --max-time 5 {url}" if user else f"curl -sf --max-time 5 {url}"

    with subtest("ollama: root and alice dial it, mallory doesn't"):
        for host in ["127.0.0.1", "[::1]"]:
            url = f"http://{host}:11434/api/version"
            machine.succeed(curl(None, url))
            machine.succeed(curl("alice", url))
            machine.fail(curl("mallory", url))

    with subtest("alloy: root only"):
        for host in ["127.0.0.1", "[::1]"]:
            url = f"http://{host}:12345/"
            machine.succeed(curl(None, url))
            machine.fail(curl("alice", url))
            machine.fail(curl("mallory", url))

    with subtest("other loopback ports stay open to everyone"):
        machine.succeed("systemd-run --unit=other -p User=mallory ${pkgs.python3}/bin/python3 -m http.server --bind 127.0.0.1 9666")
        machine.wait_for_open_port(9666)
        machine.succeed(curl("alice", "http://127.0.0.1:9666/"))
  '';
}
