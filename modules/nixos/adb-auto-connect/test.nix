# ./default.nix with real adb servers and a stand-in for a phone that announces
# Wireless debugging: a paired agent's server (user unit) logs in to it by
# itself without the module, and not with it: neither another copy of adb (by
# the environment alone), in a new user manager or one from before the switch,
# nor nixpkgs' adb without any environment. `adb connect`, by address and by
# mDNS name, still reaches the phone.
{ pkgs }:
let
  # A copy of adb that the module does not touch.
  plain = pkgs.android-tools;
  guid = "adb-TESTPHONE-abcdef";
  # adb's AdbKnownHosts protobuf (proto/adb_known_hosts.proto): one host.
  knownHosts = pkgs.runCommand "adb_known_hosts.pb" { } ''
    ${pkgs.python3}/bin/python3 -c 'import sys; g = b"${guid}"; h = bytes([10, len(g)]) + g; sys.stdout.buffer.write(bytes([10, len(h)]) + h)' > $out
  '';
  phone = pkgs.writeText "phone.py" ''
    import socket
    s = socket.create_server(("", 40000))
    while True:
        c, _ = s.accept()
        with c:
            c.settimeout(5)
            try:
                print("greeted by", c.recv(4).decode("ascii", "replace"), flush=True)
            except OSError:
                pass
  '';
in
pkgs.testers.runNixOSTest {
  # The nodes evaluate their own nixpkgs, for the module's overlay.
  node.pkgsReadOnly = false;
  name = "adb-auto-connect";

  nodes.phone = {
    networking.firewall.enable = false;
    services.avahi = {
      enable = true;
      publish = {
        enable = true;
        addresses = true;
        userServices = true;
      };
    };
    systemd.services.phone = {
      wantedBy = [ "multi-user.target" ];
      serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 ${phone}";
    };
    # Started by the test, as when somebody switches Wireless debugging on.
    systemd.services.announce.serviceConfig.ExecStart =
      "${pkgs.avahi}/bin/avahi-publish -s ${guid} _adb-tls-connect._tcp 40000 v=ADB_SECURE_SERVICE_VERSION";
  };

  nodes.host =
    { pkgs, ... }:
    {
      networking.firewall.enable = false;
      users.users.agent = {
        isNormalUser = true;
        uid = 1000;
        linger = true;
      };
      environment.systemPackages = [ pkgs.android-tools ];
      # As an agent's own unit whose tool starts adb's server.
      systemd.user.services.tool = {
        path = [ plain ];
        serviceConfig.Type = "oneshot";
        serviceConfig.RemainAfterExit = true;
        script = "adb start-server";
        restartIfChanged = false;
      };
      specialisation.fixed.configuration.imports = [ ./. ];
    };

  testScript = ''
    def agent(cmd):
        return f"su - agent -c 'XDG_RUNTIME_DIR=/run/user/1000 {cmd}'"

    def greetings():
        return int(phone.succeed("journalctl -u phone -o cat | grep -c 'greeted by CNXN' || true"))

    copy = "${plain}/bin/adb"

    def server_env(present):
        found = host.succeed("tr '\\0' '\\n' < /proc/$(pgrep -u agent -f fork-server)/environ | grep -c ADB_MDNS_AUTO_CONNECT=0 || true").strip()
        assert found == str(int(present)), f"the server's environment: {found}"

    def sees_the_phone():
        # So its silence is a decision. A fixed copy of adb: it finds the server that runs.
        host.wait_until_succeeds(agent(f"{copy} mdns services | grep ${guid}"), timeout=60)

    def quiet(start):
        host.succeed(agent(f"{copy} kill-server"))
        host.sleep(3)  # for what the old server still had under way
        before = greetings()
        host.succeed(start)
        sees_the_phone()
        host.sleep(20)
        assert greetings() == before, "a login nobody asked for"
        server_env(True)

    unit = agent("systemctl --user restart tool")

    start_all()
    phone.wait_for_unit("phone.service")
    phone.wait_for_unit("avahi-daemon.service")
    phone.succeed("systemctl start announce")
    host.wait_for_unit("user@1000.service")
    host.succeed("install -d -o agent -m 700 /home/agent/.android",
                 "install -o agent -m 600 ${knownHosts} /home/agent/.android/adb_known_hosts.pb")

    with subtest("without the module the server logs in by itself"):
        host.succeed(unit)
        server_env(False)
        phone.wait_until_succeeds("journalctl -u phone -o cat | grep 'greeted by CNXN'", timeout=60)

    with subtest("not with it, in a user manager from before the switch"):
        host.succeed("/run/current-system/specialisation/fixed/bin/switch-to-configuration test")
        quiet(unit)

    with subtest("nor in a new one"):
        host.succeed(agent(f"{copy} kill-server"), "systemctl restart user@1000.service")
        quiet(unit)

    with subtest("nor nixpkgs' adb without any environment"):
        quiet("su agent -s /bin/sh -c 'env -i HOME=/home/agent /run/current-system/sw/bin/adb start-server'")

    with subtest("logins and system units have it too"):
        host.succeed("su - agent -c 'test \"$ADB_MDNS_AUTO_CONNECT\" = 0'")
        host.succeed("systemd-run --wait --pipe env | grep -x ADB_MDNS_AUTO_CONNECT=0")

    address = host.succeed("getent ahostsv4 phone | head -n1 | cut -d' ' -f1").strip()
    for target in (f"{address}:40000", "${guid}._adb-tls-connect._tcp"):
        with subtest(f"asked for: {target}"):
            quiet(unit)
            before = greetings()
            host.execute(agent(f"timeout 20 adb connect {target}"))
            phone.wait_until_succeeds(f"test $(journalctl -u phone -o cat | grep -c 'greeted by CNXN') -gt {before}", timeout=30)
  '';
}
