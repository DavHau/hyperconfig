# A login service (edi's real oauth2-proxy unit,
# ../../nixos/wyoming-local-speech/voices-sso.nix) next to the real pocket-id
# of ./default.nix behind the real nginx vhosts, in NixOS containers; only
# the certificates and the clan vars are stand-ins.
#   edi: pocket-id's process runs for a while before it listens (a cold
#   boot): oauth2-proxy waits for it and starts once, without a failure;
#   pocket-id restarting leaves the running proxy alone; while pocket-id is
#   down (nginx answers 502) for longer than systemd's default of five quick
#   starts, the proxy keeps retrying and is back by itself afterwards, still
#   asking for a login. Meanwhile the deploy tool's failed-unit check
#   (../../nixos/infra-space/auto-deploy) names the proxy, afterwards not.
#   nginx's access log names the sign-in's paths without their queries, the
#   proxy's journal has none either; with the proxy down, nginx's error log
#   does not quote its callback's.
#   An oversized sign-in request is refused, and a made-up X-Forwarded-For
#   does not get a client around pocket-id's rate limits.
#   client: a machine with the client role only leaves queries out as well.
#   broken: pocket-id never gets ready: the boot still completes, and the
#   proxy retries (`activating`, which the sso-unit-restart-loop alert reads)
#   instead of failing for good.
{ pkgs, hyperhermes }:
let
  inherit (pkgs) lib;
  service = import ./default.nix { };
  issuerHost = "id.davhau.com";
  loginHost = "voices.davhau.com";

  evalSettings =
    role: settings:
    (lib.evalModules {
      modules = [
        (service.roles.${role}.interface { inherit lib; })
        settings
      ];
    }).config;
  roles = {
    server.machines.edi.settings = evalSettings "server" {
      appUrl = "https://${issuerHost}";
      appName = "Test";
      logo = pkgs.runCommand "logo.png" { nativeBuildInputs = [ pkgs.imagemagick ]; } "magick -size 16x16 xc:red $out";
      users.dave = {
        displayName = "Dave";
        groups = [ "voices" ];
      };
    };
    client.machines.edi.settings = evalSettings "client" {
      clients.voices = {
        name = "Voices";
        callbackURLs = [ "https://${loginHost}/oauth2/callback" ];
        pkce = true;
        allowedGroups = [ "voices" ];
      };
    };
  };
  roleModule =
    role:
    (service.roles.${role}.perInstance {
      inherit roles;
      inherit (roles.${role}.machines.edi) settings;
    }).nixosModule;

  cert = pkgs.runCommand "test-cert" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    mkdir $out
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 36500 \
      -subj /CN=test -addext subjectAltName=DNS:${issuerHost},DNS:${loginHost} \
      -keyout $out/key.pem -out $out/cert.pem
  '';

  # A cold boot: the first start runs for 12 s before it listens (longer
  # than five quick starts of the proxy). The unit runs in its data dir.
  slowPocketId = pkgs.writeShellScriptBin "pocket-id" ''
    if [ ! -e warm ]; then
      ${pkgs.coreutils}/bin/sleep 12
      ${pkgs.coreutils}/bin/touch warm
    fi
    exec ${lib.getExe (pkgs.callPackage ../../../pkgs/pocket-id_2 { })} "$@"
  '';

  # What the deploy tool reads on a machine to find its failed units.
  deployFacts = pkgs.runCommand "deploy-facts" { } ''
    sed -n "/^facts='/,/^done'$/p" ${../../nixos/infra-space/auto-deploy/auto-deploy.sh} > facts
    . "$PWD/facts"
    printf '%s\n' "$facts" > $out
  '';

  clanVars = {
    options.clan.core = {
      settings.directory = lib.mkOption { default = null; };
      vars.generators = lib.mkOption {
        type = lib.types.attrsOf (
          lib.types.submodule (
            { name, ... }:
            let
              generator = name;
            in
            {
              freeformType = lib.types.attrsOf lib.types.anything;
              options.files = lib.mkOption {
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
    };
  };

  machine =
    { config, ... }:
    {
      imports = [
        (roleModule "server")
        (roleModule "client")
        clanVars
        ../../nixos/wyoming-local-speech/voices-sso.nix
      ];
      # Not under test: DNS records, the backup. clan's vars: each
      # generator's script is run at boot.
      options.services.porkbun = lib.mkOption { type = lib.types.anything; };
      options.hyper.backupDumps = lib.mkOption { type = lib.types.anything; };
      config = {
        _module.args.inputs = {
          inherit hyperhermes;
          clan-core.clanLib.getPublicValue = _: "::1";
        };
        services.pocket-id.package = lib.mkDefault slowPocketId;
        systemd.services.test-vars = {
          requiredBy = [
            "pocket-id.service"
            "pocket-id-reconcile.service"
            "oauth2-proxy.service"
          ];
          before = config.systemd.services.test-vars.requiredBy;
          path = [
            pkgs.coreutils
            pkgs.openssl
          ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
          };
          script = lib.concatStrings (
            lib.mapAttrsToList (name: g: ''
              out=/run/test-vars/${name}
              mkdir -p "$out"
              ${g.script}
            '') config.clan.core.vars.generators
          );
        };
        networking.hosts."127.0.0.1" = [
          issuerHost
          loginHost
        ];
        security.pki.certificateFiles = [ "${cert}/cert.pem" ];
        services.nginx.virtualHosts = lib.genAttrs [ issuerHost loginHost ] (_: {
          enableACME = lib.mkForce false;
          sslCertificate = "${cert}/cert.pem";
          sslCertificateKey = "${cert}/key.pem";
        });
        environment.systemPackages = [ pkgs.curl ];
      };
    };
in
pkgs.testers.runNixOSTest {
  name = "oidc-issuer-outage";
  globalTimeout = 600;

  containers.edi = machine;
  containers.client = {
    imports = [
      (roleModule "client")
      clanVars
    ];
    services.nginx = {
      enable = true;
      virtualHosts.app.locations."/".return = "204";
    };
    environment.systemPackages = [ pkgs.curl ];
  };
  containers.broken = {
    imports = [ machine ];
    services.pocket-id.package = pkgs.writeShellScriptBin "pocket-id" "exec ${pkgs.coreutils}/bin/sleep infinity";
    # The real 5 min would only slow the test.
    systemd.services.pocket-id.serviceConfig.TimeoutStartSec = lib.mkForce "5s";
  };

  testScript = ''
    def show(m, unit, prop):
        return m.succeed(f"systemctl show -p {prop} --value {unit}").strip()

    def discovery():
        return edi.succeed("curl -s -o /dev/null -w '%{http_code}' https://${issuerHost}/.well-known/openid-configuration").strip()

    def deploy_failed(m):
        out = m.succeed("bash ${deployFacts} 60")
        return next(l for l in out.splitlines() if l.startswith("failed=")).removeprefix("failed=").split()

    def login_works():
        edi.wait_until_succeeds("curl -sf -o /dev/null http://127.0.0.1:4180/ping", timeout=60)
        assert show(edi, "oauth2-proxy", "ActiveState") == "active"
        # no session: sent to the provider, never to the app
        out = edi.succeed("curl -s -o /dev/null -w '%{http_code} %{redirect_url}' https://${loginHost}/").strip()
        assert out.startswith("307 https://${loginHost}/oauth2/start"), out
        out = edi.succeed("curl -s -o /dev/null -w '%{http_code} %{redirect_url}' https://${loginHost}/oauth2/start").strip()
        assert out.startswith("302 https://${issuerHost}/authorize?"), out
        assert "code_challenge_method=S256" in out, out

    start_all()

    with subtest("boot: the proxy waits until pocket-id answers and starts once"):
        edi.wait_for_unit("multi-user.target")
        login_works()
        started = int(show(edi, "pocket-id", "ExecMainStartTimestampMonotonic"))
        ready = int(show(edi, "pocket-id", "ActiveEnterTimestampMonotonic"))
        proxy = int(show(edi, "oauth2-proxy", "ExecMainStartTimestampMonotonic"))
        assert ready - started > 12_000_000, (started, ready)
        assert proxy > ready, (ready, proxy)
        assert show(edi, "oauth2-proxy", "NRestarts") == "0"
        assert show(edi, "pocket-id-reconcile", "Result") == "success"
        edi.succeed("journalctl -u pocket-id-reconcile | grep -F Finished")

    with subtest("an oversized sign-in request is refused, a made-up address does not evade the rate limit"):
        query = "client_id=voices&response_type=code&scope=openid&redirect_uri=https://${loginHost}/oauth2/callback&code_challenge=E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM&code_challenge_method=S256"
        post = "curl -s -o /dev/null -w '%{redirect_url}' https://${issuerHost}/authorize -d "
        out = edi.succeed(f"{post} '{query}&state=0123456789abcdef'")
        assert out.startswith("https://${issuerHost}/interaction?interaction="), out
        # in the nonce: the answer repeats the state, too long a header for nginx (502)
        out = edi.succeed(f"{post} \"{query}&state=0123456789abcdef&nonce=$(printf 'a%.0s' $(seq 9000))\"")
        assert "error=invalid_request" in out, out[:300]
        codes = edi.succeed("for i in $(seq 60); do curl -s -o /dev/null -w '%{http_code} ' -H \"X-Forwarded-For: 198.51.100.$i\" https://${issuerHost}/api/webauthn/login/start; done").split()
        assert codes[0] == "200" and "429" in codes, codes

    with subtest("the client role alone keeps queries out of the access log"):
        client.wait_for_unit("nginx.service")
        client.succeed("curl -sf 'http://127.0.0.1/callback?code=marker-client'")
        client.wait_until_succeeds("grep -F 'GET /callback?' /var/log/nginx/access.log", timeout=10)
        assert "marker-client" not in client.succeed("cat /var/log/nginx/access.log"), "a client machine logs queries"

    with subtest("the logs have the sign-in's paths without their queries"):
        edi.succeed("curl -s -o /dev/null -e 'https://${issuerHost}/login?state=marker-referer' 'https://${issuerHost}/authorize?state=marker-state'")
        edi.succeed("curl -s -o /dev/null 'https://${loginHost}/oauth2/callback?code=marker-code&state=marker-state'")
        for path in ("/authorize", "/oauth2/callback"):
            edi.wait_until_succeeds(f"grep -F '\"GET {path}?' /var/log/nginx/access.log", timeout=10)
        edi.succeed("journalctl --sync")
        logs = {"nginx": edi.succeed("cat /var/log/nginx/access.log"),
                "oauth2-proxy": edi.succeed("journalctl _SYSTEMD_UNIT=oauth2-proxy.service -o cat --no-pager")}
        leaks = [name for name, text in logs.items() if "marker-" in text or "code_challenge" in text]
        assert not leaks, f"callback queries logged: {leaks}"

    with subtest("the login proxy down: its callback's query is not in nginx's error log"):
        edi.succeed("systemctl stop oauth2-proxy.service")
        for url in ("oauth2/callback?code=marker-down&state=marker-down", "x?page=marker-page"):
            edi.succeed(f"curl -s -o /dev/null 'https://${loginHost}/{url}'")
        edi.wait_until_succeeds("journalctl _SYSTEMD_UNIT=nginx.service -o cat --no-pager | grep -F marker-page", timeout=30)
        assert "marker-down" not in edi.succeed("journalctl _SYSTEMD_UNIT=nginx.service -o cat --no-pager"), "the callback's query is in the error log"
        # nor would the 502 page's next request bring it along
        head = edi.succeed("curl -s -o /dev/null -D - 'https://${loginHost}/oauth2/callback?code=x'").lower()
        assert " 502" in head and "referrer-policy: strict-origin" in head, head
        edi.succeed("systemctl start oauth2-proxy.service")
        edi.wait_until_succeeds("curl -sf -o /dev/null http://127.0.0.1:4180/ping", timeout=60)

    with subtest("a pocket-id restart leaves the running proxy alone"):
        pid = show(edi, "oauth2-proxy", "MainPID")
        edi.succeed("systemctl restart pocket-id")
        assert discovery() == "200"  # restart returned = ready
        assert show(edi, "oauth2-proxy", "MainPID") == pid
        login_works()

    with subtest("502 for longer than five quick starts, then recovery without help"):
        edi.succeed("systemctl stop pocket-id")
        assert discovery() == "502"
        edi.succeed("systemctl restart oauth2-proxy")
        edi.wait_until_succeeds("test $(systemctl show -p NRestarts --value oauth2-proxy) -ge 7", timeout=120)
        edi.succeed("journalctl -u oauth2-proxy | grep -F '502 Bad Gateway'")
        edi.fail("systemctl is-failed oauth2-proxy")
        # systemd calls it activating; the deploy check still reports it
        assert "oauth2-proxy.service" in deploy_failed(edi)
        edi.succeed("systemctl start pocket-id")
        login_works()
        assert "oauth2-proxy.service" not in deploy_failed(edi)

    with subtest("pocket-id never ready: the boot completes, the proxy keeps retrying"):
        broken.wait_for_unit("multi-user.target", timeout=120)
        broken.wait_until_succeeds("test $(systemctl show -p NRestarts --value oauth2-proxy) -ge 7", timeout=120)
        broken.wait_until_succeeds("test $(systemctl show -p ActiveState --value oauth2-proxy) = activating", timeout=30)
        broken.fail("systemctl is-failed oauth2-proxy")
  '';
}
