# checks.headwind-mdm-phone-access: ./phone-access.nix with the real MDM server and PostgreSQL (./server.nix) on a host,
# and Roman's Agave space beside it. Everything is asked as his user in a unit with the limits of upstream's agent
# sandbox. Two other phones, one on the configuration his is copied from, must notice nothing: what the server tells
# them and their messages are compared after every command. Covers: each command as the phone's agent gets it; an APK's
# way to the phone (served by the server, byte for byte); every refusal of an APK; malformed and foreign requests; other
# accounts; the journal; his apps when the copied configuration changes; the skill.
# Not here: a phone. That another space has neither socket nor directory:
# checks.spaces, `hostSockets`; that only this phone's socket may be handed over: ../spaces/agave/handed-test.nix.
{
  pkgs,
  inputs,
  agentApk,
}:
let
  inherit (pkgs) lib;
  keys = ../spaces/test-keys;
  daemonTest = import ../spaces/test-daemon.nix { inherit pkgs; };
  sdk = agentApk.ANDROID_HOME;
  secret = source: {
    inherit source;
    mode = "0400";
  };
  fake = name: secret (pkgs.writeText name "test ${name}\n");
  hex = c: secret (pkgs.writeText "hex" (lib.concatStrings (lib.genList (_: c) 40)));

  # name -> package, version code, key ("" = unsigned), extra attributes of the manifest
  apks =
    pkgs.runCommand "test-apks"
      {
        nativeBuildInputs = [
          pkgs.apksigner
          pkgs.jdk21_headless
        ];
      }
      ''
        mkdir $out
        for k in one two; do
          keytool -genkeypair -keystore $k -storetype PKCS12 -storepass testtest -alias a -keyalg EC \
            -groupname secp256r1 -validity 10000 -dname CN=$k
        done
        make() {
          printf '%s' "<manifest xmlns:android='http://schemas.android.com/apk/res/android' package='$2' $5><application/></manifest>" > AndroidManifest.xml
          ${sdk}/build-tools/36.0.0/aapt2 link --manifest AndroidManifest.xml -I ${sdk}/platforms/android-36/android.jar \
            --version-code $3 --version-name "1.$3 it's" --min-sdk-version 26 -o app.apk
          if [ -n "$4" ]; then
            apksigner sign --ks $4 --ks-pass pass:testtest --out $out/$1.apk app.apk
          else
            cp app.apk $out/$1.apk
          fi
          rm app.apk
        }
        make app-2 org.example.app 2 one
        make app-3 org.example.app 3 one
        make app-1 org.example.app 1 one
        make app-4-other-key org.example.app 4 two
        make app-5-unsigned org.example.app 5 ""
        make agent com.hmdm.launcher 99999 one
        make store org.fdroid.fdroid 999999999 one
        make looked-for org.example.other 1 one
        make split org.example.split 1 one "split='config.de'"
        make looked-for-not org.example.third 1 one
        make second-app org.example.second_app 1 two
        cp $out/app-3.apk $out/changed.apk
        chmod +w $out/changed.apk
        printf X | dd of=$out/changed.apk bs=1 seek=100 conv=notrunc status=none
        head -c 100000 /dev/urandom > $out/noise.apk
      '';
in
pkgs.testers.runNixOSTest {
  name = "headwind-mdm-phone-access";
  globalTimeout = 1500;
  node.specialArgs = { inherit inputs; };

  nodes.host =
    { nodes, ... }:
    {
      imports = [
        ../infra-space/test-clan-stub.nix
        ../spaces
        daemonTest.hostModule
        ./server.nix
        ./secrets.nix
        ./phone-access.nix
      ];
      options.clan.core.settings = {
        machine.name = lib.mkOption { default = "som"; };
        directory = lib.mkOption { default = "/nonexistent"; };
      };
      config = {
        virtualisation.memorySize = 6144;
        virtualisation.cores = 4;
        networking.nftables.enable = true;
        networking.useNetworkd = true;
        services.nginx.enable = true; # its user may dial Tomcat
        users.users.stranger.isNormalUser = true;
        environment.systemPackages = [ pkgs.curl ];

        hyper.headwindMdm = {
          enable = true;
          publicHost = "mdm.example";
          agent = {
            version = "6.42.1";
            versionCode = 16421;
            file = "agent.apk";
          };
          apps = import ./apps.nix;
          apkReserveMiB = 1024;
          configurations.agent-mode.apps = [ "org.fdroid.fdroid" ];
          configurations.later = {
            apps = [ "com.aurora.store" ];
            reportApps."org.example.other" = "Other";
          };
          devices.his-phone = {
            configuration = lib.mkDefault "agent-mode";
            space = {
              name = "agave-roman";
              user = "t-infra";
            };
          };
          devices.same-configuration.configuration = "agent-mode";
          devices.other-configuration.configuration = "later";
        };
        # Its signed apps have no APK here, on purpose, and each start of the setup starts this: without the condition it fails.
        specialisation.moved.configuration.systemd.services =
          lib.genAttrs
            [
              "headwind-mdm-signed-apps"
              "headwind-mdm-signed-apps-again"
            ]
            (_: {
              unitConfig.ConditionPathExists = "/nonexistent";
            });
        # his phone's configuration is copied from another one
        specialisation.moved.configuration.hyper.headwindMdm = {
          devices.his-phone.configuration = "signed";
          configurations.signed = {
            apps = [
              "com.aurora.store"
              "org.example.signed"
              "org.example.taken"
            ];
            reportApps."org.example.other" = "Other";
            permissions."org.example.signed" = [ "android.permission.CAMERA" ];
          };
          # The server has the first already, the latest version of the second is from another phone's agent. Their APKs
          # are not here, so that only the setup can link them.
          signedApps = lib.genAttrs [ "org.example.signed" "org.example.taken" ] (name: {
            inherit name;
            directory = "/var/empty";
            prefix = "none";
            certSha256 = lib.concatStrings (lib.genList (_: "0") 64);
          });
        };

        hyper.spaces.agave-roman = {
          enable = true;
          address = nodes.host.networking.primaryIPv6Address;
          meshInterface = "eth1";
          adminKeys.dave = lib.trim (builtins.readFile (keys + "/admin.pub"));
          guestModules = [
            (
              { lib, ... }:
              {
                services.agave.installerIso = lib.mkForce null;
                environment.etc.apks.source = apks;
                environment.systemPackages = [ pkgs.python3 ];
              }
            )
          ];
        };

        clan.core.vars.generators.inference-api-key.files.token = { };
        environment.etc = {
          "test-vars/headwind-mdm/admin-password-hash" = hex "A";
          "test-vars/headwind-mdm/hash-secret" = hex "b";
          "test-vars/headwind-mdm/db-password" = hex "c";
          "test-vars/headwind-mdm/jwt-secret" = hex "d";
          "test-vars/headwind-mdm/device-password" = hex "e";
          "test-vars/inference-api-key/token" = fake "p0-token";
          "test-vars/space-agave-roman-hostkey/ssh_host_ed25519_key" = secret (keys + "/hostkey-agave-roman");
          "test-vars/space-agave-roman-teamclaude/key" = fake "teamclaude";
          "test-vars/space-agave-roman-tenant-ssh/id_ed25519" = secret (keys + "/tenant-agave-roman");
          "test-vars/space-agave-roman-key-nas/id_ed25519" = secret (keys + "/key-nas-agave-roman");
          "test-vars/space-agave-roman-tenant-age/identity" = secret (
            pkgs.runCommand "test-tenant-age" {
              nativeBuildInputs = [ pkgs.age ];
            } "age-keygen -pq=false -o $out"
          );
        };
      };
    };

  testScript = ''
    import hashlib, json, shlex

    HOME = "/home/t-infra"
    HIS, SAME, OTHER = "his-phone", "same-configuration", "other-configuration"
    root = "nixos-container run agave-roman -- "
    PSQL = "runuser -u headwind-mdm -- ${lib.getExe' pkgs.postgresql_17 "psql"} -h /run/headwind-mdm-pg -p 3343 -d hmdm -tA -c "

    def agent(cmd, code=0):
        """As the agent runs a command: upstream's transient unit, its limits."""
        rc, out = host.execute(
            "systemd-run -M agave-roman --pipe --quiet --collect --wait --uid=t-infra --gid=t-infra"
            " -p MemoryMax=4G -p ProtectSystem=strict -p ProtectHome=tmpfs"
            f" -p BindPaths={HOME} -p InaccessiblePaths=-/var/lib/agave -p PrivateTmp=yes -p NoNewPrivileges=yes"
            f" --working-directory={HOME} -E HOME={HOME} -E PATH=/run/current-system/sw/bin"
            f" /run/current-system/sw/bin/bash -c {shlex.quote(cmd)} 2>&1", timeout=400)
        print(cmd, out)
        assert rc == code, (cmd, rc, out)
        return out

    def sql(text):
        return host.succeed(PSQL + shlex.quote(text)).strip()

    def api(path, signed):
        s = hashlib.sha1(("b" * 40 + signed).encode()).hexdigest().upper()
        return json.loads(host.succeed(f"curl -sSf -H 'X-Request-Signature: {s}' http://127.0.0.1:3342{path}"))["data"]

    def config(n):
        c = api(f"/rest/public/sync/configuration/{n}", n)
        c["applications"].sort(key=lambda a: a["pkg"])  # the server has no order
        return c

    def fetch(n=HIS):
        """What the phone's agent gets, and with that takes."""
        path = f"/rest/notifications/device/{n}"
        return [(m["messageType"], json.loads(m["payload"]) if isinstance(m.get("payload"), str) else m.get("payload")) for m in api(path, path)]

    def others():
        return (config(SAME), config(OTHER),
                sql(f"SELECT m.id, m.messageType, m.payload, d.number FROM pushMessages m JOIN devices d ON d.id = m.deviceId WHERE d.number <> '{HIS}' ORDER BY m.id"),
                sql(f"SELECT number, configurationId, infojson FROM devices WHERE number <> '{HIS}' ORDER BY id"),
                sql("SELECT ca.* FROM configurationApplications ca JOIN configurations c ON c.id = ca.configurationId WHERE c.name NOT IN ('phone-his-phone', 'signed') ORDER BY ca.id"),
                sql("SELECT * FROM configurations WHERE name NOT IN ('phone-his-phone', 'signed') ORDER BY id"),
                sql("SELECT * FROM users ORDER BY id"), sql("SELECT * FROM settings ORDER BY id"))

    def ctl(args):
        out = json.loads(agent(f"mdmctl {args}"))
        assert others() == before, args
        return out

    def refused(args, why):
        n = sql("SELECT count(*) FROM pushMessages")
        out = agent(f"mdmctl {args}", code=1)
        assert why in out, (args, out)
        assert sql("SELECT count(*) FROM pushMessages") == n and others() == before, args
        assert files() == there, (args, files())

    def files():
        return host.succeed("ls -A /var/lib/headwind-mdm/work/files").split()

    def apps(n=HIS):
        return {a["pkg"]: a for a in config(n)["applications"]}

    host.wait_for_unit("headwind-mdm-setup.service", timeout=900)
    host.wait_until_succeeds("systemctl is-active container@agave-roman.service", timeout=300)
    host.wait_until_succeeds(root + "systemctl is-active phone-management-skill.service", timeout=120)
    host.succeed("systemctl is-active headwind-mdm-phone-his-phone.socket space-socket-agave-roman-headwind-mdm-phone.socket")

    before, there = others(), files()

    with subtest("a configuration of its own, with the same content; each new app asks the person"):
        his, same = config(HIS), before[0]
        assert his["appPermissions"] == "askall" and not same.get("appPermissions"), his
        differ = {k for k in his.keys() | same.keys() if his.get(k) != same.get(k)}
        assert differ <= {"appPermissions", "configurationId", "deviceId", "description", "applications"}, differ
        strip = lambda c: [{k: v for k, v in a.items() if k != "id"} for a in c["applications"]]
        assert strip(his) == strip(same), (his, same)
        fetch()

    with subtest("status shows one phone and nothing private"):
        info = {"model": "M", "imei": "marker-imei", "phone": "marker-phone", "serial": "marker-serial", "location": {"lat": 1},
                "applications": [{"pkg": "org.fdroid.fdroid", "version": "9"}]}
        host.succeed(PSQL + shlex.quote(f"UPDATE devices SET infojson = '{json.dumps(info)}'"))
        before = others()
        out = agent("mdmctl status")
        s = json.loads(out)
        assert s["number"] == HIS and s["reported"]["model"] == "M" and s["managed"]["org.fdroid.fdroid"]["installed"] == "9", s
        assert not any(x in out for x in ("marker", SAME, OTHER)), out

    with subtest("messages, to his phone only"):
        ctl("start org.example.app")
        ctl("screen org.example.app battery")
        ctl("screen org.example.app updates")
        ctl("screen org.example.app notifications --listener org.example.app.Listener")
        refused("screen org.example.app notifications", "--listener")
        refused("uninstall org.example.old", "ask the person")
        ctl("uninstall org.example.old --person-agreed")
        ctl("sync")
        refused("start org.example.app", "configuration update")
        got = fetch()
        assert [m[0] for m in got] == ["runApp", "intent", "intent", "intent", "uninstallApp", "configUpdated"], got
        assert got[0][1] == {"pkg": "org.example.app"} and got[4][1] == {"pkg": "org.example.old"}, got
        for p in ("com.hmdm.launcher", "org.fdroid.fdroid", "com.aurora.store"):
            refused(f"uninstall {p} --person-agreed", "manage")

    with subtest("requests that name something else, or nothing sensible"):
        raw = r"""
    import json, socket, sys
    def ask(data):
        with socket.socket(socket.AF_UNIX) as s:
            s.settimeout(30)
            s.connect("/run/headwind-mdm-phone.sock")
            s.sendall(data)
            try: s.shutdown(socket.SHUT_WR)
            except OSError: pass
            return s.makefile("rb").read().decode()
    P = "org.example.app"
    bad = [
        {"command": "start", "package": P, "number": "same-configuration"},
        {"command": "status", "number": "same-configuration"},
        {"command": "sync", "configuration": "agent-mode"},
        {"command": "start", "package": P, "url": "https://x.example/"},
        {"command": "start", "package": "x'; DELETE FROM devices; --"},
        {"command": "start", "package": ":'number'"},
        {"command": "start", "package": P + "\n\\! touch /tmp/x"},
        {"command": "start", "package": "/etc/passwd"},
        {"command": "start", "package": "a." + "b" * 200},
        {"command": "start", "package": [P]},
        {"command": "start"},
        {"command": "screen", "package": P, "what": "wipe"},
        {"command": "screen", "package": P, "what": "notifications", "listener": "a.b/../c"},
        {"command": "uninstall", "package": P, "personAgreed": "yes"},
        {"command": "uninstall", "package": P, "personAgreed": 1},
        {"command": "uninstall", "package": P},
        {"command": "install", "size": -1},
        {"command": "install", "size": True},
        {"command": "install", "size": 10**12},
        {"command": "install", "size": 5, "path": "/etc/passwd"},
        {"command": "expect", "package": P},
        {"command": "reset"}, {"command": "lock"}, {"command": "wipe"}, {"command": "room"}, {"command": "__init__"},
        {"command": ["status"]}, {}, [], None, 5,
    ]
    for r in [json.dumps(b).encode() + b"\n" for b in bad] + [b"\n", b"\xff\n", b"{" * 3000 + b"\n", b"x" * 100000 + b"\n", b"", b'{"command": "status"}']:
        try: a = ask(r)
        except (BrokenPipeError, ConnectionResetError): a = '{"error": "closed"}'
        print(r[:70], a[:90])
        assert '"ok"' not in a and "internal" not in a, (r[:200], a)
    # an upload that stops
    assert "cut off" in ask(b'{"command": "install", "size": 1000}\nPK')
    """
        n = sql("SELECT count(*) FROM pushMessages")
        host.succeed(f"cat > /var/lib/nixos-containers/agave-roman/etc/raw.py <<'EOF'\n{raw}\nEOF")
        agent("python3 /etc/raw.py")
        assert sql("SELECT count(*) FROM pushMessages") == n and others() == before and files() == there

    with subtest("nobody else: other accounts of the space, of this host; the space can't replace the socket"):
        status = """${pkgs.python3}/bin/python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); s.sendall(b"{\\"command\\": \\"status\\"}\\n"); print(s.makefile().read())' """
        assert '"ok"' in agent(status + "/run/headwind-mdm-phone.sock")
        host.fail(root + "runuser -u nobody -- " + status + "/run/headwind-mdm-phone.sock")
        host.fail(root + "runuser -u agave-roman -- " + status + "/run/headwind-mdm-phone.sock")
        for path in ("/run/space-sockets/agave-roman/headwind-mdm-phone", "/run/headwind-mdm-phone/his-phone.sock", "/run/headwind-mdm-phone/apk-check.sock"):
            host.fail("runuser -u stranger -- " + status + path)
        host.fail(root + "rm /run/space-sockets/headwind-mdm-phone")
        host.fail(root + "ls /run/headwind-mdm-phone")
        host.fail(root + "ls /run/headwind-mdm-pg")
        agent("! curl -sS -m 5 http://$(ip route show default | cut -d' ' -f3):3342/")

    with subtest("install: his APK reaches his phone, and only his"):
        one = agent("cat /etc/apks/app-2.apk | sha256sum").split()[0]
        r = ctl("install /etc/apks/app-2.apk")
        assert r["package"] == "org.example.app" and r["code"] == 2 and not r["update"], r
        assert [m[0] for m in fetch()] == ["configUpdated"]
        a = apps()["org.example.app"]
        assert a["code"] == 2 and not a.get("remove") and not a.get("runAfterInstall"), a
        f = a["url"].removeprefix("https://mdm.example/files/")
        def download(f, signed=True):
            s = hashlib.sha1(("b" * 40 + f).encode()).hexdigest() if signed else "00"
            return host.succeed(f"curl -sS -o /tmp/got -w '%{{http_code}}' -H 'X-Request-Signature: {s}' http://127.0.0.1:3342/files/{f}").strip()
        assert download(f) == "200" and host.succeed("sha256sum /tmp/got").split()[0] == one
        assert download(f, signed=False) == "403"
        assert "org.example.app" not in apps(SAME) and "org.example.app" not in apps(OTHER)
        s = json.loads(agent("mdmctl status"))
        assert s["installedFromHere"] == ["org.example.app"] and s["managed"]["org.example.app"] == {"wanted": "1.2_it", "installed": None}, s
        there = files()

    with subtest("install: what is refused, without a trace"):
        for name, why in {
            "app-4-other-key": "another signer", "app-5-unsigned": "no valid signature", "changed": "refused", "noise": "refused",
            "app-2": "only a higher", "app-1": "only a higher", "agent": "agent manages", "store": "managed by the server",
            "looked-for": "only looks for", "split": "split",
        }.items():
            refused(f"install /etc/apks/{name}.apk", why)
        refused("remove org.example.app", "ask the person")
        refused("uninstall org.example.app --person-agreed", "remove")
        refused("remove org.fdroid.fdroid --person-agreed", "not installed from here")

    with subtest("install: the server's last free space is the database's, status goes on"):
        free = int(host.succeed("df --output=avail -B1M /var/lib/headwind-mdm | tail -1"))
        host.succeed(f"fallocate -l {free - 900}M /var/lib/filler")
        refused("install /etc/apks/app-3.apk", "no room")
        ctl("status")
        host.succeed("rm /var/lib/filler")

    with subtest("update, a second app"):
        assert ctl("install /etc/apks/app-3.apk")["update"]
        ctl("install /etc/apks/second-app.apk")
        assert apps()["org.example.app"]["code"] == 3 and "org.example.second_app" in apps()
        assert len(files()) == len(there) + 1, files()  # the old version's file is gone

    with subtest("the setup and a deploy leave his apps alone; what the server manages follows its configuration"):
        host.succeed("systemctl restart headwind-mdm-setup.service")
        assert {"org.example.app", "org.example.second_app", "org.fdroid.fdroid"} <= apps().keys()
        fetch()
        for p, file in (("org.example.signed", "org.example.signed_7.apk"), ("org.example.taken", "own_other_org.example.taken_7.apk")):
            sql(f"INSERT INTO applications (pkg, name, customerId) VALUES ('{p}', '{p}', 1)")
            sql(f"INSERT INTO applicationVersions (applicationId, version, versionCode, url) SELECT id, '7', 7, 'https://mdm.example/files/{file}' FROM applications WHERE pkg = '{p}'")
            sql(f"UPDATE applications a SET latestVersion = v.id FROM applicationVersions v WHERE v.applicationId = a.id AND a.pkg = '{p}'")
        host.execute("/run/current-system/specialisation/moved/bin/switch-to-configuration test >&2", timeout=300)
        host.wait_for_unit("headwind-mdm-setup.service")
        host.succeed("systemctl stop headwind-mdm-signed-apps.timer headwind-mdm-signed-apps.path; systemctl reset-failed 'headwind-mdm-signed-apps*' || true")
        assert apps().keys() == {"com.hmdm.launcher", "org.example.app", "org.example.second_app", "com.aurora.store", "org.example.other", "org.example.signed"}, apps().keys()
        assert [(s["packageId"], s["name"], s["value"]) for s in config(HIS)["applicationSettings"]] == [("org.example.signed", "grant_permissions", "android.permission.CAMERA")]
        got = fetch()
        assert got == [("configUpdated", None)], got
        now = others()
        assert now == before, [(a, b) for a, b in zip(before, now) if a != b]

        there = files()
        refused("uninstall org.example.signed --person-agreed", "managed by the server")

    with subtest("remove"):
        ctl("remove org.example.app --person-agreed")
        got = fetch()
        assert got == [("uninstallApp", {"pkg": "org.example.app"}), ("configUpdated", None)], got
        assert "org.example.app" not in apps() and "org.example.second_app" in apps()
        assert not [f for f in files() if "org.example.app" in f], files()
        assert sql("SELECT count(*) FROM applications WHERE pkg = 'org.example.app'") == "0"
        ctl("install /etc/apks/app-4-other-key.apk")  # its signer is no longer known
        there = files()

    with subtest("another phone on his configuration: nothing changes for it"):
        sql(f"UPDATE devices SET configurationId = (SELECT id FROM configurations WHERE name = 'phone-his-phone') WHERE number = '{SAME}'")
        before = others()
        refused("install /etc/apks/app-5-unsigned.apk", "signature")
        refused("remove org.example.second_app --person-agreed", "nothing was changed")
        refused("install /etc/apks/looked-for-not.apk", "nothing was changed")
        assert others() == before and files() == there
        host.succeed("systemctl restart headwind-mdm-setup.service")
        before = others()

    with subtest("a phone that is off gets no endless queue; the journal names what was done; no unit failed"):
        fetch()
        agent("for i in $(seq 20); do mdmctl start org.example.app > /dev/null || exit 1; done")
        refused("start org.example.app", "wait for the phone already")
        ctl("status")
        lines = host.succeed("journalctl -t headwind-mdm-phone -o cat")
        for line in ("start org.example.app: ok", "install org.example.app 2 signer", "remove org.example.app: ok", "refused: "):
            assert line in lines, line
        assert "marker" not in lines
        host.fail("systemctl list-units --failed --no-legend | grep -E 'headwind|space-socket'")

    with subtest("the skill is there for his agent"):
        assert "name: phone-management" in agent(f"cat {HOME}/.omp/agent/skills/phone-management/SKILL.md")
  '';
}
