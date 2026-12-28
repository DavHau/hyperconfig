# ./nextcloud.nix as bam runs it, in a container, asked the way edi's proxy
# does (its address, the public name); only the clan vars and pocket-id's
# settings are stand-ins. The sign-in's callback has a location of its own:
#   - it still reaches Nextcloud's user_oidc, with the same answer as through
#     the general PHP location;
#   - a sign-in whose code the provider (a stub) answers with nonsense hands
#     that code over, and the error Nextcloud logs about it does not name it;
#   - with PHP down its query is in neither of nginx's logs and its page does
#     not pass the address on, while the general location (the callback's way
#     before) shows both.
{ pkgs }:
let
  inherit (pkgs) lib;
  anything = lib.mkOption { type = lib.types.anything; };

  # pocket-id's place: discovery works, the token endpoint answers no JSON
  # and keeps what it was sent.
  provider = pkgs.writers.writePython3 "provider-stub" { flakeIgnore = [ "E501" ]; } ''
    import http.server
    import json

    BASE = "http://127.0.0.1:9000"


    class Stub(http.server.BaseHTTPRequestHandler):
        def answer(self, body):
            self.send_response(200)
            self.end_headers()
            self.wfile.write(body.encode())

        def do_GET(self):
            self.answer(json.dumps({"issuer": BASE, "authorization_endpoint": BASE + "/authorize", "token_endpoint": BASE + "/token", "jwks_uri": BASE + "/jwks"}))

        def do_POST(self):
            with open("/run/token-request", "wb") as f:
                f.write(self.rfile.read(int(self.headers["Content-Length"])))
            self.answer("nonsense")


    http.server.HTTPServer(("127.0.0.1", 9000), Stub).serve_forever()
  '';
in
pkgs.testers.runNixOSTest {
  name = "nextcloud-callback-log";
  globalTimeout = 1200;

  containers.bam = {
    imports = [
      ./nextcloud.nix
      # on bam from the oidc client role
      ../../modules/nixos/nginx-log-no-query.nix
    ];
    options.hyper = {
      backupDumps = anything;
      oidc = anything;
    };
    options.clan.core = {
      settings.directory = lib.mkOption { default = null; };
      vars.generators = anything;
    };
    config = {
      # edi's address
      _module.args.inputs.clan-core.clanLib.getPublicValue = _: "127.0.0.1";
      hyper.oidc = {
        issuer = "http://127.0.0.1:9000";
        clients.nextcloud = {
          clientId = "nextcloud";
          secretFile = "${pkgs.writeText "client-secret" "test"}";
        };
      };
      systemd.services.provider-stub = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = provider;
      };
      # the stub's address
      services.nextcloud.settings.allow_local_remote_servers = true;
      environment.systemPackages = [ pkgs.curl ];
    };
  };

  testScript = ''
    import json
    import re

    def get(path, cookies=""):
        """status, headers (lower case) and body"""
        status = bam.succeed(
            "curl -s -D /tmp/head -o /tmp/body -w '%{http_code}' -H 'Host: nc.davhau.com' "
            f"-H 'Cookie: {cookies}' "
            f"'http://127.0.0.1:82{path}'").strip()
        return status, bam.succeed("cat /tmp/head").lower(), bam.succeed("cat /tmp/body")

    callback = "/apps/user_oidc/code"
    bam.wait_for_unit("multi-user.target")
    bam.wait_until_succeeds("nextcloud-occ status | grep -F 'installed: true'", timeout=600)

    with subtest("the callback reaches user_oidc as before"):
        for path, marker in ((callback, "marker-up"), ("/index.php" + callback, "marker-general")):
            status, _, body = get(f"{path}?code={marker}&state={marker}")
            assert status == "403" and "The received state has expired" in body, (path, status, body[-600:])

    with subtest("a failing sign-in: Nextcloud's own log does not name the code"):
        bam.wait_for_open_port(9000)
        status, head, _ = get("/apps/user_oidc/login/1")
        raw = bam.succeed("cat /tmp/head")
        state = re.search(r"[?&]state=([A-Z0-9]+)", raw)
        assert status == "303" and state, head
        # by hand: they are `Secure`, and this is plain http
        jar = dict(c.split("=", 1) for c in re.findall(r"(?im)^set-cookie: ([^;\r\n]+)", raw))
        cookies = "; ".join(f"{k}={v}" for k, v in jar.items())
        status, _, body = get(f"{callback}?code=marker-log&state={state[1]}", cookies)
        assert status == "403" and "Failed to contact the OIDC provider token endpoint" in body, (status, body[-600:])
        assert "code=marker-log" in bam.succeed("cat /run/token-request"), "the code did not reach the provider"
        own = "journalctl -t Nextcloud -o cat --no-pager"
        bam.wait_until_succeeds(f"{own} | grep -F 'Invalid JSON response from IdP token endpoint'", timeout=30)
        entries = [json.loads(line) for line in bam.succeed(own).splitlines() if line.startswith("{")]
        assert any(e["url"] == callback or e["url"].startswith(callback + "?") for e in entries), [e["url"] for e in entries]
        leaks = sorted({k for e in entries for k, v in e.items() if "marker-log" in json.dumps(v) or state[1] in json.dumps(v)})
        assert not leaks, f"the code is in Nextcloud's log: {leaks}"

    with subtest("PHP down: the callback's query is in neither log"):
        bam.succeed("systemctl stop phpfpm-nextcloud.service")
        status, head, _ = get(callback + "?code=marker-down&state=marker-down")
        assert status == "502" and "referrer-policy: strict-origin" in head, head
        status, head, _ = get("/index.php" + callback + "?code=marker-old")
        assert status == "502" and "referrer-policy" not in head, head
        journal = "journalctl _SYSTEMD_UNIT=nginx.service -o cat --no-pager"
        bam.wait_until_succeeds(f"{journal} | grep -F marker-old", timeout=30)
        errors = bam.succeed(journal)
        assert "marker-down" not in errors and "marker-up" not in errors, "the callback's query is in the error log"
        access = bam.succeed("cat /var/log/nginx/access.log")
        assert f'"GET {callback}? HTTP/1.1" 502 ' in access, access
        assert "marker-" not in access, "a query is in the access log"
  '';
}
