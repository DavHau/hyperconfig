# ./nextcloud.nix as bam runs it, in a container, asked the way edi's proxy
# does (its address, the public name); only the clan vars and pocket-id's
# settings are stand-ins. The sign-in's callback has a location of its own:
#   - it still reaches Nextcloud's user_oidc, with the same answer as through
#     the general PHP location;
#   - with PHP down its query is in neither of nginx's logs and its page does
#     not pass the address on, while the general location (the callback's way
#     before) shows both.
{ pkgs }:
let
  inherit (pkgs) lib;
  anything = lib.mkOption { type = lib.types.anything; };
in
pkgs.testers.runNixOSTest {
  name = "nextcloud-callback-log";
  globalTimeout = 1200;

  containers.bam = {
    imports = [ ./nextcloud.nix ];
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
        issuer = "https://id.example.com";
        clients.nextcloud = {
          clientId = "nextcloud";
          secretFile = "${pkgs.writeText "client-secret" "test"}";
        };
      };
      environment.systemPackages = [ pkgs.curl ];
    };
  };

  testScript = ''
    def get(path):
        """status, headers (lower case) and body"""
        status = bam.succeed(
            "curl -s -D /tmp/head -o /tmp/body -w '%{http_code}' -H 'Host: nc.davhau.com' "
            f"'http://127.0.0.1:82{path}'").strip()
        return status, bam.succeed("cat /tmp/head").lower(), bam.succeed("cat /tmp/body")

    callback = "/apps/user_oidc/code"
    bam.wait_for_unit("multi-user.target")
    bam.wait_until_succeeds("nextcloud-occ status | grep -F 'installed: true'", timeout=600)

    with subtest("the callback reaches user_oidc as before"):
        for path, marker in ((callback, "marker-up"), ("/index.php" + callback, "marker-general")):
            status, _, body = get(f"{path}?code={marker}&state={marker}")
            assert status == "403" and "The received state has expired" in body, (path, status, body[-600:])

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
