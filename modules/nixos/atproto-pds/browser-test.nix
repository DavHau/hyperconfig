# The PDS's own pages in a real browser (headless Chromium, ./test-browser.py)
# behind the module's nginx on https (self-signed). Covered: an app signs in
# through SSO and consent to its code; Deny returns to the app; a link or
# redirect address of an unknown scheme is neither passed on by the server
# nor used by two of the pages (consent, sign-up); a native app's own scheme
# is accepted; the way back to the app goes to the address stored with its
# request, whatever the link says; a sign-in that cannot start is shown, not
# repeated; the security headers; no page trips the Content-Security-Policy
# (start page, sign-in, sign-up, consent, the account pages, the cookie page
# iPhones get), which does stop an inline script; the XRPC API's CORS answers
# are unchanged.
{ pkgs }:
let
  parts = import ./test-parts.nix { inherit pkgs; };
  python = pkgs.python3.withPackages (ps: [ ps.playwright ]);
  browsers = pkgs.playwright-driver.browsers.override {
    withFirefox = false;
    withWebkit = false;
    withFfmpeg = false;
  };
  cert = pkgs.runCommand "atproto-pds-test-cert" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    mkdir $out
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 \
      -subj /CN=pds.davhau.com -addext subjectAltName=DNS:pds.davhau.com \
      -keyout $out/key.pem -out $out/cert.pem
  '';
in
pkgs.testers.runNixOSTest {
  name = "atproto-pds-browser";
  globalTimeout = 900;

  containers.sso = {
    imports = [
      ./.
      parts.clanStub
      parts.secrets
      parts.ssoPieces
    ];
    networking.hosts."127.0.0.1" = [
      "pds.davhau.com"
      "app.localhost"
    ];
    hyper.atprotoPds = {
      enable = true;
      hostname = "pds.davhau.com";
      handleDomain = "davhau.com";
      tls = {
        onlySSL = true;
        sslCertificate = "${cert}/cert.pem";
        sslCertificateKey = "${cert}/key.pem";
      };
      accounts.dave = {
        handle = "dave.davhau.com";
        email = "info@davhau.com";
        ssoSubject = "dave-sub-0001";
        passwordless = true;
        admin = true;
      };
      sso = parts.ssoSettings;
    };
    # the test's apps publish their metadata on http://127.0.0.1
    services.tranquil-pds.settings.server.allow_private_fetch = true;
    # more sign-ins a minute than a person makes
    services.tranquil-pds.settings.server.disable_rate_limiting = true;
    environment.systemPackages = [ pkgs.curl ];
  };

  testScript = ''
    sso.wait_for_unit("atproto-pds-accounts.service", timeout=300)
    sso.wait_for_unit("nginx.service")
    sso.wait_for_unit("test-idp.service")

    PDS = "https://pds.davhau.com"

    def headers(path, *args):
        out = sso.succeed(f"curl -sk -o /dev/null -D - {' '.join(args)} '{PDS}{path}'")
        print(path, out)
        got = {}
        for line in out.splitlines()[1:]:
            if ":" in line:
                k, v = line.split(":", 1)
                got.setdefault(k.lower(), []).append(v.strip())
        return got

    with subtest("security headers on the PDS's pages"):
        for path in ("/", "/app/oauth/consent", "/app/login", "/oauth/authorize", "/oauth/sso/providers", "//xrpc/x"):
            h = headers(path)
            assert h["x-content-type-options"] == ["nosniff"], h
            assert h["referrer-policy"] == ["same-origin"], h
            (csp,) = h["content-security-policy"]
            for part in ("default-src 'none'", "frame-ancestors 'none'", "base-uri 'none'"):
                assert part in csp, csp
            script = [d for d in csp.split("; ") if d.startswith("script-src")][0]
            assert "unsafe" not in script and "'self'" not in script, script
        # a browser that revalidates its copy gets the policy too
        etag = headers("/")["etag"][0]
        h = headers("/", f"-H 'If-None-Match: {etag}'")
        assert "content-security-policy" in h and "content-type" not in h, h

    with subtest("the XRPC API and its CORS"):
        h = headers("/xrpc/com.atproto.server.describeServer", "-H 'Origin: https://app.example.com'")
        assert h["access-control-allow-origin"] == ["*"], h
        assert h["content-security-policy"] == ["default-src 'none'; frame-ancestors 'none'; sandbox"], h
        h = headers("/xrpc/com.atproto.repo.createRecord", "-X OPTIONS -H 'Origin: https://app.example.com'",
                    "-H 'Access-Control-Request-Method: POST' -H 'Access-Control-Request-Headers: dpop,authorization'")
        assert h["access-control-allow-origin"] == ["*"], h
        assert "dpop" in h["access-control-allow-headers"][0], h

    with subtest("the pages in a browser"):
        rc, out = sso.execute(
            "PLAYWRIGHT_BROWSERS_PATH=${browsers} PLAYWRIGHT_SKIP_VALIDATE_HOST_REQUIREMENTS=true HOME=/tmp "
            "timeout 500 ${python}/bin/python3 ${./test-browser.py} 2>&1")
        print(out)
        assert rc == 0 and "BROWSER ALL OK" in out, out[-3000:]
  '';
}
