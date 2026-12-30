# checks.headwind-mdm-own-server: the stages of ./own-server.nix with two real MDM servers, this host's and the one in
# Roman's Agave space, behind the real nginx rules. Covers: his server answers his phone at its own name and nobody
# without a signature (but the unsigned status report, ./web.nix); no admin UI, no enrolment; other accounts of the host don't reach it; its secrets are not this
# host's; each stage's effect; his mdmctl before and after, an APK from the space to the phone included; the old server
# refuses afterwards, and still has the agent's file; the backup.
# Not here: TLS, and a phone (./e2e/move.py).
{
  pkgs,
  inputs,
  agentApk,
}:
let
  inherit (pkgs) lib;
  keys = ../spaces/test-keys;
  daemonTest = import ../spaces/test-daemon.nix { inherit pkgs; };
  secret = source: {
    inherit source;
    mode = "0400";
  };
  fake = name: secret (pkgs.writeText name "test ${name}\n");
  hex = c: secret (pkgs.writeText "hex" (lib.concatStrings (lib.genList (_: c) 40)));
  sdk = agentApk.ANDROID_HOME;
  # Under the watch app's name; neither server knows it before.
  watchApp =
    pkgs.runCommand "watch-app.apk"
      {
        nativeBuildInputs = [
          pkgs.apksigner
          pkgs.jdk21_headless
        ];
      }
      ''
        keytool -genkeypair -keystore k -storetype PKCS12 -storepass testtest -alias a -keyalg EC \
          -groupname secp256r1 -validity 10000 -dname CN=k
        echo "<manifest xmlns:android='http://schemas.android.com/apk/res/android' package='com.davhau.pebblelink'><application/></manifest>" > AndroidManifest.xml
        ${sdk}/build-tools/36.0.0/aapt2 link --manifest AndroidManifest.xml -I ${sdk}/platforms/android-36/android.jar \
          --version-code 20 --version-name 1 --min-sdk-version 26 -o app.apk
        apksigner sign --ks k --ks-pass pass:testtest --out $out app.apk
      '';
  anything =
    default:
    lib.mkOption {
      type = lib.types.anything;
      inherit default;
    };
in
pkgs.testers.runNixOSTest {
  name = "headwind-mdm-own-server";
  globalTimeout = 1800;
  node.specialArgs = { inherit inputs; };

  nodes.host =
    { config, nodes, ... }:
    {
      imports = [
        ../infra-space/test-clan-stub.nix
        ../spaces
        daemonTest.hostModule
        ./server.nix
        ./secrets.nix
        ./phone-access.nix
        ./own-server.nix
      ];
      options = {
        clan.core.settings = {
          machine.name = lib.mkOption { default = "som"; };
          directory = lib.mkOption { default = "/nonexistent"; };
        };
        clan.core.state = lib.mkOption { type = lib.types.attrsOf lib.types.anything; };
        hyper.porkbunRecords.records = anything { };
        networking.publicIPv6 = anything {
          interface = "eth1";
          token = "::1";
        };
        services.hyperhermes.exposure = anything {
          publicIPv4 = "192.0.2.1";
          acmeCert = _: { };
          virtualHost = _: { };
        };
      };
      config = {
        virtualisation.memorySize = 8192;
        virtualisation.cores = 4;
        networking.nftables.enable = true;
        networking.useNetworkd = true;
        security.acme.certs = lib.mkForce { };
        users.users.stranger.isNormalUser = true;
        environment.systemPackages = [ pkgs.curl ];
        services.nginx = {
          enable = true;
          inherit
            (import ./web.nix { inherit lib; } {
              backend = "";
              apkGateInclude = "";
              apkFile = "agent.apk";
              agentJson = "";
              enrollDir = "";
            })
            appendHttpConfig
            ;
        };

        hyper.headwindMdm = {
          enable = true;
          publicHost = "mdm.example";
          agent = {
            version = "6.42.1";
            versionCode = 16421;
            file = "agent.apk";
          };
          apps = import ./apps.nix;
          configurations.agent-mode.apps = [ "org.fdroid.fdroid" ];
          devices.other-phone.configuration = "agent-mode";
          devices.his-phone = lib.mkIf (config.hyper.headwindMdm.removedDevices == [ ]) {
            configuration = "agent-mode";
            space = {
              name = "agave-roman";
              user = "t-infra";
            };
          };
          ownServers.his-phone = {
            space = "agave-roman";
            user = "t-infra";
            host = "his.example";
          };
        };
        specialisation.sent.configuration.hyper.headwindMdm.devices.his-phone.moveTo =
          "https://his.example";
        specialisation.active.configuration.hyper.headwindMdm = {
          devices.his-phone = {
            space = lib.mkForce null;
            ownConfiguration = true;
            moveTo = "https://his.example";
          };
          ownServers.his-phone.active = true;
        };
        specialisation.moved.configuration.hyper.headwindMdm = {
          removedDevices = [ "his-phone" ];
          ownServers.his-phone.active = true;
        };

        hyper.spaces.agave-roman = {
          enable = true;
          address = nodes.host.networking.primaryIPv6Address;
          meshInterface = "eth1";
          adminKeys.dave = lib.trim (builtins.readFile (keys + "/admin.pub"));
          guestModules = [
            {
              services.agave.installerIso = lib.mkForce null;
              hyper.headwindMdm.apkReserveMiB = 512; # of the test's small disk
              environment.etc."watch.apk".source = watchApp;
            }
          ];
        };

        clan.core.vars.generators.inference-api-key.files.token = { };
        environment.etc = lib.mapAttrs' (n: v: lib.nameValuePair "test-vars/${n}" v) {
          "headwind-mdm/admin-password-hash" = hex "A";
          "headwind-mdm/hash-secret" = hex "b";
          "headwind-mdm/db-password" = hex "c";
          "headwind-mdm/jwt-secret" = hex "d";
          "headwind-mdm/device-password" = hex "e";
          "space-agave-roman-headwind-mdm/admin-password-hash" = hex "F";
          "space-agave-roman-headwind-mdm/hash-secret" = hex "b";
          "space-agave-roman-headwind-mdm/db-password" = hex "1";
          "space-agave-roman-headwind-mdm/jwt-secret" = hex "2";
          "space-agave-roman-headwind-mdm/device-password" = hex "3";
          "inference-api-key/token" = fake "p0-token";
          "space-agave-roman-hostkey/ssh_host_ed25519_key" = secret (keys + "/hostkey-agave-roman");
          "space-agave-roman-teamclaude/key" = fake "teamclaude";
          "space-agave-roman-tenant-ssh/id_ed25519" = secret (keys + "/tenant-agave-roman");
          "space-agave-roman-key-nas/id_ed25519" = secret (keys + "/key-nas-agave-roman");
          "space-agave-roman-tenant-age/identity" = secret (
            pkgs.runCommand "test-tenant-age" {
              nativeBuildInputs = [ pkgs.age ];
            } "age-keygen -pq=false -o $out"
          );
        };
      };
    };

  testScript =
    { nodes, ... }:
    ''
      import hashlib, json, shlex

      HIS = "his-phone"
      GUEST = "${nodes.host.containers.agave-roman.localAddress}"
      root = "nixos-container run agave-roman -- "
      PSQL = "runuser -u headwind-mdm -- ${lib.getExe' pkgs.postgresql_17 "psql"} -h /run/headwind-mdm-pg -p 3343 -d hmdm -tA -c "

      def sig(what):
          return hashlib.sha1(("b" * 40 + what).encode()).hexdigest().upper()

      def curl(url, signed=None, args=""):
          """(status, body) at the front, by its name"""
          s = f"-H 'X-Request-Signature: {sig(signed)}'" if signed else ""
          out = host.succeed(f"curl -sS -m 30 --resolve his.example:80:127.0.0.1 {s} {args} -w '\\n%{{http_code}}' http://{url}")
          body, code = out.rsplit("\n", 1)
          return int(code), body

      def his_server(signed=True):
          return curl(f"his.example/rest/public/sync/configuration/{HIS}", HIS if signed else None)

      def our_server(n=HIS):
          return json.loads(host.succeed(f"curl -sS -H 'X-Request-Signature: {sig(n)}' http://127.0.0.1:3342/rest/public/sync/configuration/{n}"))

      def his(sql):
          return host.succeed(root + PSQL + shlex.quote(sql)).strip()

      def ours(sql):
          return host.succeed(PSQL + shlex.quote(sql)).strip()

      def fetch_ours():
          """As the phone does: takes its waiting messages."""
          path = f"/rest/notifications/device/{HIS}"
          return [m["messageType"] for m in json.loads(host.succeed(f"curl -sSf -H 'X-Request-Signature: {sig(path)}' http://127.0.0.1:3342{path}"))["data"]]

      def fetch_his():
          path = f"/rest/notifications/device/{HIS}"
          code, body = curl(f"his.example{path}", path)
          assert code == 200, (code, body)
          return [m["messageType"] for m in json.loads(body)["data"]]

      def agent(cmd, code=0):
          rc, out = host.execute(
              "systemd-run -M agave-roman --pipe --quiet --collect --wait --uid=t-infra --gid=t-infra -p PrivateTmp=yes -p NoNewPrivileges=yes"
              f" -E PATH=/run/current-system/sw/bin /run/current-system/sw/bin/bash -c {shlex.quote(cmd)} 2>&1", timeout=400)
          assert rc == code, (cmd, rc, out)
          return out

      def ready():
          host.wait_for_unit("headwind-mdm-setup.service", timeout=900)
          host.wait_until_succeeds("systemctl is-active container@agave-roman.service", timeout=300)
          host.wait_until_succeeds(root + "systemctl is-active headwind-mdm-setup.service", timeout=900)

      def switch(name):
          host.succeed(f"/run/booted-system/specialisation/{name}/bin/switch-to-configuration test >&2", timeout=900)
          ready()

      ready()

      with subtest("stage 1: his server knows his phone, and it alone; ours still manages it"):
          code, body = his_server()
          assert code == 200 and json.loads(body)["status"] == "OK", (code, body)
          assert his("SELECT number FROM devices") == HIS
          assert our_server()["status"] == "OK" and not our_server()["data"].get("newServerUrl")
          assert json.loads(agent("mdmctl status"))["number"] == HIS
          fetch_ours()
          agent("mdmctl start org.example.app")
          assert fetch_ours() == ["runApp"]
          assert ours("SELECT count(*) FROM pushMessages WHERE messageType = 'runApp'") == "1"
          assert his("SELECT count(*) FROM pushMessages WHERE messageType = 'runApp'") == "0"

      with subtest("its front: signed device calls only, no admin UI, no enrolment"):
          assert '"OK"' not in his_server(signed=False)[1].replace(" ", "")
          for path in ("", "index.html", "rest/public/auth/login", "rest/private/devices", "enroll/x.apk", "rest/internal/x"):
              assert curl(f"his.example/{path}")[0] in (403, 404), path
          assert curl("his.example/files/x.apk")[0] == 403

      with subtest("the agent's file comes from this host, where it is signed"):
          host.succeed("echo signed-here > /var/lib/headwind-mdm/work/files/agent.apk; chown headwind-mdm /var/lib/headwind-mdm/work/files/agent.apk")
          host.succeed(f"install -d /run/headwind-mdm-nginx; echo 'set $headwind_apk_signature \"{sig('/agent.apk')}\";' > /run/headwind-mdm-nginx/apk-gate.conf; systemctl reload nginx")
          host.wait_until_succeeds(f"curl -sS --resolve his.example:80:127.0.0.1 -H 'X-Request-Signature: {sig('/agent.apk')}' http://his.example/files/agent.apk | grep -q signed-here", timeout=30)
          assert curl("his.example/files/agent.apk")[0] == 403

      with subtest("accounts: strangers here don't reach his server, his secrets are his own"):
          host.fail(f"runuser -u stranger -- curl -sS -m 5 http://{GUEST}:3342/")
          host.succeed(f"curl -sS -m 5 -o /dev/null http://{GUEST}:3342/")
          assert his("SELECT password FROM users WHERE id = 1") != ours("SELECT password FROM users WHERE id = 1")
          agent("! cat /run/credentials/@system/headwind-mdm-hash-secret")
          agent("! ls /var/lib/headwind-mdm/work")

      with subtest("stage 2: ours sends the phone there"):
          switch("sent")
          assert our_server()["data"]["newServerUrl"] == "https://his.example", our_server()
          assert not our_server("other-phone")["data"].get("newServerUrl")
          assert int(ours("SELECT count(*) FROM pushMessages m JOIN devices d ON d.id = m.deviceId WHERE d.number = 'his-phone' AND messageType = 'configUpdated'")) >= 1

      with subtest("stage 3: his mdmctl uses his server, ours still knows the phone"):
          switch("active")
          assert our_server()["data"]["newServerUrl"] == "https://his.example"
          n = ours("SELECT count(*) FROM pushMessages")
          agent("mdmctl sync")
          assert ours("SELECT count(*) FROM pushMessages") == n
          assert "configUpdated" in fetch_his()

      with subtest("stage 4: ours refuses the phone and forgets it"):
          switch("moved")
          assert our_server()["status"] != "OK", our_server()
          assert ours("SELECT number FROM devices") == "other-phone"
          assert our_server("other-phone")["status"] == "OK"
          assert his_server()[0] == 200 and json.loads(his_server()[1])["status"] == "OK"
          assert json.loads(agent("mdmctl status"))["number"] == HIS
          agent("mdmctl start org.example.app")
          assert fetch_his() == ["runApp"]
          assert his("SELECT count(*) FROM pushMessages WHERE messageType = 'runApp'") == "1"
          host.fail(root + "runuser -u nobody -- /run/current-system/sw/bin/mdmctl status")

      with subtest("an APK from his space reaches his phone, through his server alone"):
          assert json.loads(agent("mdmctl install /etc/watch.apk"))["code"] == 20
          assert "configUpdated" in fetch_his()
          [app] = [a for a in json.loads(his_server()[1])["data"]["applications"] if a["pkg"] == "com.davhau.pebblelink"]
          name = app["url"].removeprefix("https://his.example/files/")
          assert curl(f"his.example/files/{name}", name)[0] == 200
          assert curl(f"his.example/files/{name}")[0] == 403
          assert ours("SELECT count(*) FROM applications WHERE pkg = 'com.davhau.pebblelink'") == "0"

      with subtest("the agent's next version still comes from this host"):
          host.succeed(f"curl -sSf --resolve his.example:80:127.0.0.1 -H 'X-Request-Signature: {sig('/agent.apk')}' http://his.example/files/agent.apk | grep -q signed-here")

      with subtest("his server comes back by itself, and the space's start doesn't wait for it"):
          assert "headwind-mdm.service" not in host.succeed(root + "systemctl list-dependencies --plain multi-user.target")
          host.succeed(root + "systemctl stop headwind-mdm-postgres.service")
          host.fail(root + "systemctl is-active headwind-mdm.service")
          host.wait_until_succeeds(root + "systemctl is-active headwind-mdm-setup.service", timeout=300)
          assert json.loads(his_server()[1])["status"] == "OK"

      with subtest("the backup holds his database"):
          host.succeed("systemctl start headwind-mdm-backup-his-phone.service")
          host.succeed("tar -xOf /var/backup/headwind-mdm/his-phone/state.tar dump/all.sql | grep -c his-phone")  # -q would end tar early
          host.fail("systemctl list-units --failed --no-legend | grep -E 'headwind|space-socket'")
          host.fail(root + "systemctl list-units --failed --no-legend | grep headwind")
    '';
}
