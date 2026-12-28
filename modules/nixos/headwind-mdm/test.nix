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
# cannot dial Tomcat's or PostgreSQL's port.
{ pkgs, agentApk }:
let
  inherit (pkgs) lib;
  publicPort = 8443;
  host = "mdm.example";
  stubs = import ../lan-front/test-stubs.nix { inherit pkgs; };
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
      ];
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
        assert main and main[0]["url"] == "https://${host}/files/headwind-mdm-agent-6.42.apk", main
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
        assert som.succeed(q + "\"SELECT count(*) FROM pushMessages\"").strip() == "2"
        assert som.succeed(q + "\"SELECT count(*) FROM configurationApplications ca JOIN applications a ON a.id = ca.applicationId WHERE a.pkg = 'com.aurora.store' AND ca.action = 1\"").strip() == "1"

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
