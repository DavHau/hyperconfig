# ./server.nix and ./agent-sign.nix with som's settings in a NixOS
# container, fronted by ./web.nix in ../lan-front's vhosts (pocket-id
# stubbed: ../lan-front/test-stubs.nix; plain HTTP, som's is TLS)
# (checks.x86_64-linux.headwind-mdm). The clan vars are made by the real
# generator scripts. Covered: the server boots on its own PostgreSQL with
# the upstream WAR; headwind-mdm-setup renames the admin and sets the
# vars password (admin/admin refused, the vars password accepted through
# the gated vhost via the JWT login API); without a pocket-id session the
# admin UI and its API are a 307 to the login; /rest/internal is 403; the
# agent's configuration call for papa-pixel10a passes without the gate,
# signed with the hash secret, and returns the agent-mode configuration
# (our agent as main app with its URL, no kiosk, long polling), unsigned
# or for an unknown number it is refused (no device created); the signed
# agent is served only with its signature and matches /agent.json (whose
# signing cert matches the key's); raw-path tricks are 403; another uid
# cannot dial Tomcat's or PostgreSQL's port. Signed apps (./signed_apps.py):
# another signer, another person's build and a missing file change nothing;
# a new APK reaches the configuration without a deploy, the other
# configuration stays without it, an unchanged one sends no message.
# mdmctl: status without private fields, the token of one phone only, and
# the messages as the agent gets them.
{ pkgs, agentApk }:
let
  inherit (pkgs) lib;
  publicPort = 8443;
  host = "mdm.example";
  stubs = import ../lan-front/test-stubs.nix { inherit pkgs; };
  sdk = agentApk.ANDROID_HOME;
  signedPkg = "org.example.signed";
  signedManifest = pkgs.writeText "AndroidManifest.xml" ''
    <manifest xmlns:android="http://schemas.android.com/apk/res/android" package="${signedPkg}"><application/></manifest>
  '';
  signedApk =
    code: owner:
    pkgs.runCommand "signed-${toString code}.apk" { nativeBuildInputs = [ pkgs.zip ]; } ''
      ${sdk}/build-tools/36.0.0/aapt2 link --manifest ${signedManifest} \
        -I ${sdk}/platforms/android-36/android.jar --version-code ${toString code} \
        --version-name 1-${toString code} --min-sdk-version 26 -o app.apk
      mkdir assets
      echo '{"host": "${owner}", "port": 443}' > assets/app.json
      zip -q -X app.apk assets/app.json
      cp app.apk $out
    '';
  clanStub = {
    options.clan.core.vars.generators = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule (
          { name, ... }:
          let
            generator = name;
          in
          {
            freeformType = lib.types.attrsOf lib.types.anything;
            options.files = lib.mkOption {
              default = { };
              type = lib.types.attrsOf (
                lib.types.submodule (
                  { name, ... }:
                  {
                    freeformType = lib.types.attrsOf lib.types.anything;
                    options.path = lib.mkOption {
                      type = lib.types.str;
                      default = "/run/test-vars/${generator}/${name}";
                    };
                  }
                )
              );
            };
          }
        )
      );
    };
    options.clan.core.state = lib.mkOption { type = lib.types.anything; };
  };
in
pkgs.testers.runNixOSTest {
  name = "headwind-mdm";
  globalTimeout = 1500;

  containers.som =
    { config, ... }:
    let
      cfg = config.hyper.headwindMdm;
      web = import ./web.nix { inherit lib; } {
        backend = "127.0.0.1:${toString cfg.port}";
        apkGateInclude = "/run/headwind-mdm-nginx/apk-gate*.conf";
        apkFile = cfg.agent.file;
        agentJson = "${cfg.stateDir}/agent/agent.json";
        enrollDir = "/run/headwind-mdm-enroll";
      };
      vhosts = import ../lan-front/vhosts.nix { inherit lib; } {
        name = "headwind-mdm";
        port = null;
        hostNames = [ ];
        inherit (web) locations publicLocations;
        passCookies = [ "hsid" ];
        public = stubs.public {
          inherit host;
          port = publicPort;
        };
      };
      gens = config.clan.core.vars.generators;
      makeVars = lib.concatStrings (
        lib.mapAttrsToList (n: g: ''
          if [ ! -d /run/test-vars/${n} ]; then
            out=$(mktemp -d)
            (export out; PATH=${lib.makeBinPath g.runtimeInputs}:${pkgs.bash}/bin; ${pkgs.writeShellScript "gen-${n}" g.script})
            mv "$out" /run/test-vars/${n}
          fi
        '') gens
      );
    in
    {
      imports = [
        ./server.nix
        ./secrets.nix
        ./agent-sign.nix
        ../nginx-log-no-query.nix
        clanStub
      ];
      hyper.headwindMdm = {
        enable = true;
        publicHost = host;
        agent.package = agentApk;
        configurations.agent-mode.apps = [
          "org.fdroid.fdroid"
          "com.aurora.store"
        ];
        apps = import ./apps.nix;
        configurations.agent-mode-signed = {
          apps = [ signedPkg ];
          reportApps."org.example.other" = "Other";
          permissions.${signedPkg} = [
            "android.permission.CAMERA"
            "android.permission.BLUETOOTH_SCAN"
          ];
        };
        signedApps.${signedPkg} = {
          name = "Signed";
          directory = "/var/lib/signed";
          prefix = "app-one";
          # The test's key exists only at runtime: the test puts its own in.
          certSha256 = lib.concatStrings (lib.genList (_: "0") 64);
          assets."assets/app.json".host = "one.example";
        };
        devices.phone-signed = {
          configuration = "agent-mode-signed";
          description = "test phone 2";
        };
        devices.papa-pixel10a = {
          configuration = "agent-mode";
          description = "test phone";
        };
      };
      systemd.services.test-vars = {
        wantedBy = [ "multi-user.target" ];
        before = [
          "headwind-mdm-postgres.service"
          "headwind-mdm.service"
          "headwind-mdm-setup.service"
          "headwind-mdm-agent-sign.service"
        ];
        requiredBy = [
          "headwind-mdm-postgres.service"
          "headwind-mdm-agent-sign.service"
        ];
        path = [ pkgs.coreutils ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          set -eu
          install -d -m 0700 /run/test-vars
          ${makeVars}
        '';
      };
      networking.firewall.enable = false;
      services.nginx = {
        enable = true;
        appendHttpConfig = vhosts.httpConfig + web.appendHttpConfig;
        inherit (vhosts) virtualHosts;
      };
      # only the oauth2-proxy stand-in (the backend is the real server)
      systemd.services.stub-oauth2 = (stubs.services { backendPort = 1; }).stub-oauth2;
      users.users.probe = {
        isNormalUser = true;
        uid = 1500;
      };
      environment.systemPackages = [
        pkgs.curl
        pkgs.jq
        pkgs.apksigner
        pkgs.unzip
        pkgs.jdk21_headless
      ];
      systemd.tmpfiles.rules = [ "d /var/lib/signed 0755 root root -" ];
    };

  testScript = ''
    import hashlib, json

    som.wait_for_unit("headwind-mdm-agent-sign.service")
    som.wait_for_unit("nginx.service")
    som.wait_for_unit("headwind-mdm.service", timeout=600)
    som.wait_for_unit("headwind-mdm-setup.service", timeout=900)

    U = "http://127.0.0.1:${toString publicPort}"
    H = "-H 'Host: ${host}'"
    GATE = "-H 'Cookie: _stub_session=ok'"
    def curl(args):
        return som.succeed(f"curl -sS {H} {args}")
    def code(args):
        return curl(f"-o /dev/null -w '%{{http_code}}' {args}").strip()
    secret = som.succeed("cat /run/test-vars/headwind-mdm/hash-secret").strip()
    def sig(s):
        return hashlib.sha1((secret + s).encode()).hexdigest().upper()
    def md5u(s):
        return hashlib.md5(s.encode()).hexdigest().upper()

    with subtest("admin UI and its API need the pocket-id gate"):
        assert code(f"{U}/") == "307", code(f"{U}/")
        assert code(f"-X POST {U}/rest/public/jwt/login") == "307"
        assert code(f"{U}/rest/private/devices/search") == "307"
        assert code(f"{GATE} {U}/rest/internal/alert") == "403"
        assert code(f"{U}/rest/internal/alert") == "403"

    with subtest("admin login: vars password works, admin/admin does not"):
        pw = som.succeed("cat /run/test-vars/headwind-mdm/admin-password").strip()
        bad = code(f"{GATE} -H 'Content-Type: application/json' -X POST {U}/rest/public/jwt/login "
                   f"-d '{json.dumps({'login': 'admin', 'password': md5u('admin')})}'")
        assert bad == "401", bad
        out = curl(f"{GATE} -H 'Content-Type: application/json' -X POST {U}/rest/public/jwt/login "
                   f"-d '{json.dumps({'login': 'mdm-admin', 'password': md5u(pw)})}' -w '\\n%{{http_code}}'")
        body, status = out.rsplit("\n", 1)
        assert status == "200", out
        token = json.loads(body)["id_token"]
        # the token works on the private API through the gate
        devs = curl(f"{GATE} -H 'Authorization: Bearer {token}' -H 'Content-Type: application/json' "
                    f"-X POST {U}/rest/private/devices/search -d '{{}}'")
        assert "papa-pixel10a" in devs, devs

    with subtest("device API: public, signed, only known numbers"):
        n = "papa-pixel10a"
        r = json.loads(curl(f"-H 'X-Request-Signature: {sig(n)}' {U}/rest/public/sync/configuration/{n}"))
        assert r["status"] == "OK", r
        d = r["data"]
        assert d["kioskMode"] is False, d.get("kioskMode")
        assert d["pushOptions"] == "polling", d.get("pushOptions")
        main = [a for a in d["applications"] if a["pkg"] == "com.hmdm.launcher"]
        assert main and main[0]["url"] == "https://${host}/files/headwind-mdm-agent-${agentApk.version}.apk", main
        r = json.loads(curl(f"{U}/rest/public/sync/configuration/{n}"))
        assert r["status"] == "ERROR", r
        r = json.loads(curl(f"-H 'X-Request-Signature: {sig('intruder1')}' {U}/rest/public/sync/configuration/intruder1"))
        assert r["status"] == "ERROR", r
        assert som.succeed("runuser -u headwind-mdm -- ${lib.getExe' pkgs.postgresql_17 "psql"} -h /run/headwind-mdm-pg -p 3343 -d hmdm -tA -c \"SELECT count(*) FROM devices WHERE number='intruder1'\"").strip() == "0"
        assert code(f"-H 'X-Request-Signature: {sig(n)}' {U}/rest/notifications/device/{n}") == "200"
        assert code(f"-X DELETE {U}/rest/public/sync/configuration/{n}") == "403"
        # never reaches Tomcat ungated: refused, or the gated "/" (login)
        assert code(f"'{U}/rest/public/sync/configuration/{n};x=1'") in ("403", "307")
        assert code(f"'{U}/rest/public/sync/configuration/%70apa'") == "403"

    with subtest("agent APK: only with its signature, matches agent.json"):
        meta = json.loads(curl(f"{U}/agent.json"))
        f = meta["file"]
        assert code(f"{U}/files/{f}") == "403"
        assert code(f"-H 'X-Request-Signature: 00' {U}/files/{f}") == "403"
        curl(f"-H 'X-Request-Signature: {sig(f)}' -o /tmp/agent.apk -f {U}/files/{f}")
        got = som.succeed("sha256sum /tmp/agent.apk").split()[0]
        assert got == meta["apkSha256"], (got, meta)
        certs = som.succeed("apksigner verify --print-certs /tmp/agent.apk")
        assert meta["signingCertSha256"] in certs, certs
        assert meta["signingCertSha256"] == som.succeed("cat /run/test-vars/headwind-mdm-agent/cert-sha256").strip()
        assert meta["deviceAdminComponent"] == "com.hmdm.launcher/.AdminReceiver"
        som.succeed("unzip -p /tmp/agent.apk hyper-secrets.properties | grep -q request_signature=")
        assert code(f"-X POST {U}/files/{f}") == "403"
        assert code(f"{U}/files/") in ("403", "404")
        assert code(f"{U}/files/x.apk") == "403"
        assert code(f"-X PUT {U}/rest/plugins/deviceinfo/deviceinfo/public/papa-pixel10a") == "307"

    with subtest("pinned apps: in the configuration, served signed, idempotent"):
        n = "papa-pixel10a"
        apps = json.loads('${builtins.toJSON (import ./apps.nix)}')
        d = json.loads(curl(f"-H 'X-Request-Signature: {sig(n)}' {U}/rest/public/sync/configuration/{n}"))["data"]
        for pkg, a in apps.items():
            got = [x for x in d["applications"] if x["pkg"] == pkg]
            assert len(got) == 1, (pkg, d["applications"])
            x = got[0]
            f = f"{pkg}_{a['versionCode']}.apk"
            assert x["url"] == f"https://${host}/files/{f}", x
            assert x["version"] == a["version"] and x["code"] == a["versionCode"], x
            assert not any(x.get(k) for k in ("remove", "runAfterInstall", "useKiosk", "runAtBoot")), x
            assert code(f"{U}/files/{f}") == "403"
            assert code(f"-H 'X-Request-Signature: 00' {U}/files/{f}") == "403"
            curl(f"-H 'X-Request-Signature: {sig(f)}' -f -o /tmp/app.apk {U}/files/{f}")
            assert som.succeed("sha256sum /tmp/app.apk").split()[0] == a["sha256"], pkg
        q = "runuser -u headwind-mdm -- ${lib.getExe' pkgs.postgresql_17 "psql"} -h /run/headwind-mdm-pg -p 3343 -d hmdm -tA -c "
        state = "\"SELECT (SELECT count(*) FROM pushMessages), (SELECT count(*) FROM applications), (SELECT count(*) FROM applicationVersions), (SELECT count(*) FROM configurationApplications)\""
        # the first setup linked the apps: one configUpdated for the phone
        assert som.succeed(q + "\"SELECT count(*) FROM pushMessages m JOIN devices d ON d.id = m.deviceId WHERE d.number = 'papa-pixel10a' AND m.messageType = 'configUpdated'\"").strip() == "1"
        before = som.succeed(q + state)
        som.succeed("systemctl restart headwind-mdm-setup.service")
        assert som.succeed(q + state) == before, (before, som.succeed(q + state))
        # an app unlinked in the UI comes back (and the phone is told)
        som.succeed(q + "\"DELETE FROM configurationApplications WHERE applicationId = (SELECT id FROM applications WHERE pkg = 'com.aurora.store')\"")
        som.succeed("systemctl restart headwind-mdm-setup.service")
        assert som.succeed(q + state) != before
        assert som.succeed(q + "\"SELECT count(*) FROM pushMessages m JOIN devices d ON d.id = m.deviceId WHERE d.number = 'papa-pixel10a'\"").strip() == "2"
        assert som.succeed(q + "\"SELECT count(*) FROM configurationApplications ca JOIN applications a ON a.id = ca.applicationId WHERE a.pkg = 'com.aurora.store' AND ca.action = 1\"").strip() == "1"

    with subtest("signed apps: checked, then handed over without a deploy"):
        # what the phone on the other configuration is told: it must not notice any of this
        def untouched():
            n = "papa-pixel10a"
            d = json.loads(curl(f"-H 'X-Request-Signature: {sig(n)}' {U}/rest/public/sync/configuration/{n}"))["data"]
            rows = som.succeed(q + "\"SELECT ca.* FROM configurationApplications ca JOIN configurations c ON c.id = ca.configurationId WHERE c.name = 'agent-mode' ORDER BY ca.id\"")
            sent = som.succeed(q + "\"SELECT count(*) FROM pushMessages m JOIN devices d ON d.id = m.deviceId WHERE d.number = 'papa-pixel10a'\"")
            return d, rows, sent
        other_phone = untouched()
        assert {a["pkg"] for a in other_phone[0]["applications"]} == {"com.hmdm.launcher", "org.fdroid.fdroid", "com.aurora.store"}
        UNIT = "headwind-mdm-signed-apps.service"
        PKG = "${signedPkg}"
        def config(n):
            return json.loads(curl(f"-H 'X-Request-Signature: {sig(n)}' {U}/rest/public/sync/configuration/{n}"))["data"]
        def offered(n):
            return {a["pkg"]: a for a in config(n)["applications"]}
        def pushes():
            return int(som.succeed(q + "\"SELECT count(*) FROM pushMessages m JOIN devices d ON d.id = m.deviceId WHERE d.number = 'phone-signed'\""))
        def sign(src, name):
            som.succeed(f"apksigner sign --ks /root/ks --ks-pass pass:testtest --out /root/{name} {src}", f"mv /root/{name} /var/lib/signed/{name}")
        def run(ok=True):
            som.execute(f"systemctl reset-failed {UNIT}")
            (som.succeed if ok else som.fail)(f"systemctl start {UNIT}")
        som.succeed("systemctl stop headwind-mdm-signed-apps.path")
        som.succeed("keytool -genkeypair -keystore /root/ks -storetype PKCS12 -storepass testtest -alias a -keyalg EC -groupname secp256r1 -validity 100 -dname CN=t")
        run(ok=False)
        assert PKG not in offered("phone-signed")
        sign("${signedApk 2 "one.example"}", "app-one-2.apk")
        run(ok=False)
        som.succeed(f"journalctl -u {UNIT} | grep -q 'another signer'")
        assert PKG not in offered("phone-signed")
        cert = som.succeed("apksigner verify --print-certs /var/lib/signed/app-one-2.apk | sed -n 's/.*SHA-256 digest: //p' | sort -u").strip()
        assert len(cert) == 64, cert
        # the same command with the test's signer in its settings
        argv = som.succeed(f"systemctl show -p ExecStart --value {UNIT}").split("argv[]=")[1].split(" ;")[0].split()
        som.succeed(f"sed 's/{'0' * 64}/{cert}/' {argv[-1]} > /etc/signed.json", "chmod 644 /etc/signed.json")
        som.succeed(f"mkdir -p /run/systemd/system/{UNIT}.d")
        som.succeed(f"printf '[Service]\\nExecStart=\\nExecStart=%s\\n' '{' '.join(argv[:-1])} /etc/signed.json' > /run/systemd/system/{UNIT}.d/key.conf", "systemctl daemon-reload")
        before = pushes()
        run()
        a = offered("phone-signed")[PKG]
        f = f"{PKG}_2.apk"
        assert a["url"] == f"https://${host}/files/{f}" and a["code"] == 2, a
        assert PKG not in offered("papa-pixel10a")
        assert code(f"{U}/files/{f}") == "403"
        curl(f"-H 'X-Request-Signature: {sig(f)}' -f -o /tmp/s.apk {U}/files/{f}")
        som.succeed("cmp /tmp/s.apk /var/lib/signed/app-one-2.apk")
        assert pushes() == before + 1, (before, pushes())
        run()
        som.succeed("systemctl restart headwind-mdm-setup.service")
        assert pushes() == before + 1, "a message without a change"
        assert offered("phone-signed")[PKG]["code"] == 2
        # somebody else's build with a higher version changes nothing
        sign("${signedApk 4 "two.example"}", "app-one-4.apk")
        run(ok=False)
        assert offered("phone-signed")[PKG]["code"] == 2
        som.succeed("rm /var/lib/signed/app-one-4.apk")
        run()
        # the next release, by itself
        som.succeed("systemctl start headwind-mdm-signed-apps.path")
        sign("${signedApk 3 "one.example"}", "app-one-3.apk")
        som.wait_until_succeeds(f"test -e /var/lib/headwind-mdm/work/files/{PKG}_3.apk -a ! -e /var/lib/headwind-mdm/work/files/{PKG}_2.apk", timeout=120)
        assert offered("phone-signed")[PKG]["code"] == 3
        assert config("phone-signed")["appPermissions"] == "askall", "an older agent would grant everything"
        assert not config("papa-pixel10a").get("appPermissions")
        granted = [s for s in config("phone-signed")["applicationSettings"] if s["name"] == "grant_permissions"]
        assert [(s["packageId"], s["value"]) for s in granted] == [(PKG, "android.permission.CAMERA,android.permission.BLUETOOTH_SCAN")], granted
        assert untouched() == other_phone, (untouched(), other_phone)

    with subtest("mdmctl: status, a token for one phone, messages"):
        def ctl(args):
            return json.loads(som.succeed(f"mdmctl {args}"))
        other = offered("phone-signed")["org.example.other"]
        assert not other.get("url") and not other.get("remove"), other
        info = {"model": "M", "imei": "marker-imei", "phone": "marker-phone", "location": {"lat": 1},
                "applications": [{"pkg": "org.example.other", "version": "9"}]}
        sql = f"UPDATE devices SET infojson = '{json.dumps(info)}' WHERE number = 'phone-signed'"
        som.succeed(q + "\"" + sql.replace('"', '\\"') + "\"")
        raw = som.succeed("mdmctl status")
        assert "marker" not in raw and "location" not in raw, raw
        [p] = ctl("status phone-signed")
        assert p["present"] == {"org.example.other": True} and p["reported"]["model"] == "M", p
        assert p["managed"][PKG] == {"wanted": "1-3", "installed": None}, p
        for forged in ({"model": "a\u2028b", "applications": [None, 1, {"pkg": []}]}, {"applications": 5}, []):
            sql = f"UPDATE devices SET infojson = '{json.dumps(forged)}' WHERE number = 'phone-signed'"
            som.succeed(q + "\"" + sql.replace('"', '\\"') + "\"")
            assert ctl("status phone-signed")[0]["present"] == {"org.example.other": False}
        def token(n):
            return [x["value"] for x in config(n).get("applicationSettings") or [] if x["name"] == "enrollToken"]
        digest = ctl(f"expect phone-signed {PKG}")["sha256"]
        [t] = token("phone-signed")
        assert hashlib.sha256(t.encode()).hexdigest() == digest and token("papa-pixel10a") == []
        som.fail(f"journalctl -b | grep -q {t}")
        ctl(f"expect phone-signed {PKG}")
        assert len(token("phone-signed")) == 1 and token("phone-signed") != [t]
        ctl(f"forget phone-signed {PKG}")
        assert token("phone-signed") == ['""'], "the agent clears nothing it gets no value for"
        path = "/rest/notifications/device/phone-signed"
        def fetch():
            return json.loads(curl(f"-H 'X-Request-Signature: {sig(path)}' {U}{path}"))["data"]
        som.fail(f"mdmctl start phone-signed {PKG}")  # an update is waiting
        som.fail(f"mdmctl screen phone-signed {PKG} battery")
        assert {m["messageType"] for m in fetch()} == {"configUpdated"}
        ctl(f"start phone-signed {PKG}")
        ctl(f"screen phone-signed {PKG} battery")
        som.fail("mdmctl uninstall phone-signed org.example.other")
        ctl("uninstall phone-signed org.example.other --person-agreed")
        som.fail("mdmctl uninstall phone-signed com.hmdm.launcher --person-agreed")
        som.fail("mdmctl sync no-such-phone")
        got = fetch()
        assert [m["messageType"] for m in got] == ["runApp", "intent", "uninstallApp"], got
        def payload(m):
            return json.loads(m["payload"]) if isinstance(m["payload"], str) else m["payload"]
        assert payload(got[-3]) == {"pkg": PKG} and payload(got[-2])["data"] == f"package:{PKG}", got

    with subtest("the setup alone restores a signed app's permissions"):
        value = "SELECT value FROM configurationApplicationSettings WHERE name = 'grant_permissions'"
        before = som.succeed(q + f"\"{value}\"")
        som.succeed(q + "\"UPDATE configurationApplicationSettings SET value = 'android.permission.RECORD_AUDIO' WHERE name = 'grant_permissions'\"")
        som.succeed("systemctl stop headwind-mdm-signed-apps.path headwind-mdm-signed-apps.timer headwind-mdm-signed-apps.service")
        # the setup starts it: keep it from doing the work here
        off = "/run/systemd/system/headwind-mdm-signed-apps.service.d"
        som.succeed(f"mkdir -p {off} && printf '[Unit]\\nConditionPathExists=/nonexistent\\n' > {off}/off.conf && systemctl daemon-reload")
        som.succeed("systemctl restart headwind-mdm-setup.service")
        assert som.succeed(q + f"\"{value}\"") == before
        som.succeed(f"rm {off}/off.conf && systemctl daemon-reload")
        som.succeed("systemctl start headwind-mdm-signed-apps.path headwind-mdm-signed-apps.timer")

    with subtest("signed apps: a start while the setup is stopped is skipped and made up for"):
        som.wait_until_succeeds("test -z \"$(systemctl list-jobs --no-legend 'headwind-mdm-*')\"", timeout=60)
        som.succeed("systemctl stop headwind-mdm-setup.service")
        cursor = som.succeed("journalctl -n 0 --show-cursor").split("cursor: ")[1].strip()
        def said(text):
            return text in som.succeed(f"journalctl -u {UNIT} --after-cursor '{cursor}' -o cat")
        som.succeed(f"systemctl start {UNIT}")
        assert not said("version ") and not said("Dependency failed")
        assert "failed" not in som.succeed("systemctl list-units --failed --no-legend 'headwind-mdm-*'")
        som.succeed("systemctl start headwind-mdm-setup.service")
        som.wait_until_succeeds(f"journalctl -u {UNIT} --after-cursor '{cursor}' -o cat | grep -q '^{PKG}: version '", timeout=60)

    with subtest("a phone that is put on another configuration is told, once"):
        som.succeed(q + "\"UPDATE devices SET configurationId = (SELECT id FROM configurations WHERE name = 'agent-mode') WHERE number = 'phone-signed'\"")
        before = pushes()
        som.succeed("systemctl restart headwind-mdm-setup.service")
        assert pushes() == before + 1 and PKG in offered("phone-signed")
        som.succeed("systemctl restart headwind-mdm-setup.service")
        assert pushes() == before + 1
        assert untouched() == other_phone

    with subtest("enrollment window: APK at the token path only while open"):
        som.succeed("systemctl start headwind-mdm-enroll-window.service")
        # nginx's group on the dir once the main process runs (systemd
        # re-chowns a RuntimeDirectory at ExecStart), the URL root-only
        assert som.succeed("stat -c %U:%G:%a /run/headwind-mdm-enroll").strip() == "root:nginx:750"
        assert som.succeed("stat -c %U:%G:%a /run/headwind-mdm-enroll.url").strip() == "root:root:600"
        tok = som.succeed("cat /run/headwind-mdm-enroll.url").strip().rsplit("/", 1)[1][:-4]
        curl(f"-f -o /tmp/enroll.apk {U}/enroll/{tok}.apk")
        assert som.succeed("sha256sum /tmp/enroll.apk").split()[0] == meta["apkSha256"]
        assert code(f"{U}/enroll/") in ("403", "404"), code(f"{U}/enroll/")
        assert code(f"{U}/enroll/x.apk") in ("403", "404")
        assert code(f"'{U}/enroll/x.apk?t=marker-query'") in ("403", "404")
        som.wait_until_succeeds("journalctl -t headwind_enroll | grep -qF 'GET /enroll/x.apk?'", timeout=30)
        som.fail("journalctl -t headwind_enroll | grep -q marker-query")
        som.succeed("systemctl stop headwind-mdm-enroll-window.service")
        assert code(f"{U}/enroll/{tok}.apk") == "404"
        som.fail("test -e /run/headwind-mdm-enroll.url")
        som.succeed("systemctl start headwind-mdm-enroll-window.service")
        tok2 = som.succeed("cat /run/headwind-mdm-enroll.url").strip().rsplit("/", 1)[1][:-4]
        assert tok2 != tok and code(f"{U}/enroll/{tok}.apk") == "404"
        som.succeed("systemctl stop headwind-mdm-enroll-window.service")

    with subtest("a wrong signature never puts the expected one in the logs"):
        good = sig("papa-pixel10a")
        code(f"-H 'X-Request-Signature: 00' {U}/rest/notification/polling/papa-pixel10a -m 5")
        code(f"-H 'X-Request-Signature: 00' {U}/files/x.apk")
        som.fail(f"journalctl -b | grep -q {good}")
        som.fail(f"grep -rq {good} /var/lib/headwind-mdm/work/logs")

    with subtest("loopback ports: only the service (and nginx) may dial"):
        som.fail("runuser -u probe -- curl -sS -m 5 http://127.0.0.1:3342/")
        som.fail("runuser -u probe -- curl -sS -m 5 http://127.0.0.1:3343/")
        som.succeed("runuser -u nginx -- curl -sS -m 5 -o /dev/null http://127.0.0.1:3342/")
  '';
}
