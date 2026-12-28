# ./default.nix with som's names (../../../machines/som/atproto-pds.nix) in
# a NixOS container, nginx on plain http (no certificate here). Covered:
# atproto-pds-accounts creates dave.davhau.com as did:web:dave.davhau.com
# with the bootstrap invite code; dave.davhau.com/.well-known/did.json and
# /atproto-did through nginx (Host kept) and resolveHandle; createSession
# with the password var; a rerun is a no-op (hash untouched); a changed var
# replaces the password (old one refused) and revokes what the old one made
# (session access and refresh tokens, app passwords); /metrics is not
# served through nginx; a restart of the PDS reruns the
# unit without a bootstrap code; signup without an invite code is refused;
# the handle host serves nothing else; a non-root, non-nginx uid cannot
# dial the PDS port.
#
# A second container (`sso`) runs the same module as som now has it: Dave's
# account passwordless and signed in through OIDC SSO, against a stand-in
# provider (./test-idp.py, signs in at once as the subject its file
# names). Covered: the account is created passwordless (no hash, no
# password login); the login page's provider list holds the button; an
# app's atproto OAuth sign-in (PAR, login page, SSO, IdP, callback,
# consent, DPoP token; ./test-sso-flow.py) ends signed in as
# did:web:dave.davhau.com without a password; another subject at the same
# provider (same email) gets the sign-up page, not Dave's account; a link
# moved to another subject (as the PDS's UI could) is put back by the next
# run, and the rerun is idempotent. Login CSRF (the patched tranquil binds
# an SSO sign-in to the browser that started it): a flow started in one
# browser and finished by another's IdP session is refused and the starter
# gets no tokens (nor by replaying the callback); consent for an SSO
# sign-in from another browser is refused; a callback without the
# browser's cookie is refused. SSO sign-up without an invite code is
# refused; an ID token with a wrong issuer, audience or nonce does not sign
# in. A refused sign-up leaves no request_uri in the PDS's journal.
# nginx's logs name the sign-in's paths without their query (code,
# request_uri, state), also when the PDS is down.
# Back in the first container, Dave's password account with a live
# OAuth grant (Agave's case on som) is switched to passwordless + SSO by
# the accounts script with that config: the password stops working, the
# grant's refresh token still works (SSO sign-in itself: the sso container).
{ pkgs }:
let
  inherit (pkgs) lib;
  inherit (import ./test-parts.nix { inherit pkgs; })
    clanStub
    python
    secrets
    ssoPieces
    ssoSettings
    ;
  bcrypt = pkgs.python3.withPackages (ps: [ ps.bcrypt ]);
  ssoFlow = pkgs.writeShellScriptBin "sso-flow" "exec ${python}/bin/python3 ${./test-sso-flow.py} http://127.0.0.1 pds.davhau.com \"$@\"";
in
pkgs.testers.runNixOSTest {
  name = "atproto-pds";
  globalTimeout = 900;

  containers.som = {
    imports = [
      ./.
      clanStub
      secrets
    ];
    hyper.atprotoPds = {
      enable = true;
      hostname = "pds.davhau.com";
      handleDomain = "davhau.com";
      tls = { };
      accounts.dave = {
        handle = "dave.davhau.com";
        email = "info@davhau.com";
        admin = true;
      };
    };
    systemd.tmpfiles.rules = [
      "d /run/test-vars/atproto-pds-dave-password 0700 root root -"
      "f /run/test-vars/atproto-pds-dave-password/password 0400 root root - Pds1-initialPassw0rd"
    ];
    users.users.mallory = {
      isNormalUser = true;
      uid = 1500;
    };
    environment.systemPackages = [
      pkgs.curl
      pkgs.jq
      ssoFlow
    ];
  };

  containers.sso = {
    imports = [
      ./.
      clanStub
      secrets
      ssoPieces
      # on som from the oidc client role
      ../nginx-log-no-query.nix
    ];
    hyper.atprotoPds = {
      enable = true;
      hostname = "pds.davhau.com";
      handleDomain = "davhau.com";
      tls = { };
      accounts.dave = {
        handle = "dave.davhau.com";
        email = "info@davhau.com";
        ssoSubject = "dave-sub-0001";
        passwordless = true;
        admin = true;
      };
      # sorts before dave: the admin is made first all the same
      accounts.anna = {
        handle = "anna.davhau.com";
        email = "anna@pds.davhau.com";
        ssoSubject = "anna-sub-0004";
        passwordless = true;
      };
      sso = ssoSettings;
    };
    environment.systemPackages = [
      pkgs.curl
      ssoFlow
    ];
  };

  testScript = ''
    import json

    def xrpc(method, body=None, host="pds.davhau.com", code=200, token=None):
        cmd = f"curl -s -o /tmp/out -w '%{{http_code}}' -H 'Host: {host}' "
        if token is not None:
            cmd += f"-H 'Authorization: Bearer {token}' "
        if body is not None:
            cmd += f"-H 'Content-Type: application/json' --data '{json.dumps(body)}' "
        cmd += f"http://127.0.0.1/xrpc/{method}"
        status = som.succeed(cmd).strip()
        out = som.succeed("cat /tmp/out")
        assert status == str(code), f"{method}: {status} {out}"
        return json.loads(out) if out.strip() else {}

    def login(password, code=200):
        return xrpc("com.atproto.server.createSession",
                    {"identifier": "dave.davhau.com", "password": password}, code=code)

    def pw_hash():
        return som.succeed(
            "runuser -u tranquil-pds -- psql -d tranquil-pds -tAc "
            "\"SELECT password_hash FROM users WHERE did = 'did:web:dave.davhau.com'\"").strip()

    start_all()

    with subtest("the oneshot creates the account with the bootstrap invite code"):
        som.wait_for_unit("atproto-pds-accounts.service", timeout=300)
        som.succeed("journalctl -u atproto-pds-accounts -o cat | grep -F 'dave: created did:web:dave.davhau.com'")
        som.wait_for_unit("nginx.service")

    with subtest("did:web document on the handle host, through nginx"):
        doc = json.loads(som.succeed(
            "curl -sf -H 'Host: dave.davhau.com' http://127.0.0.1/.well-known/did.json"))
        print(doc)
        assert doc["id"] == "did:web:dave.davhau.com", doc
        svc = [s for s in doc["service"] if s["id"] == "#atproto_pds"]
        assert svc and svc[0]["serviceEndpoint"] == "https://pds.davhau.com", doc
        assert "at://dave.davhau.com" in doc.get("alsoKnownAs", []), doc
        did = som.succeed(
            "curl -sf -H 'Host: dave.davhau.com' http://127.0.0.1/.well-known/atproto-did").strip()
        assert did == "did:web:dave.davhau.com", did
        # nothing else of the PDS on the handle host
        som.succeed(
            "test $(curl -s -o /dev/null -w '%{http_code}' -H 'Host: dave.davhau.com' "
            "http://127.0.0.1/xrpc/_health) = 404")

    with subtest("resolveHandle"):
        r = xrpc("com.atproto.identity.resolveHandle?handle=dave.davhau.com")
        assert r["did"] == "did:web:dave.davhau.com", r

    with subtest("login with the var's password"):
        s = login("Pds1-initialPassw0rd")
        assert s["did"] == "did:web:dave.davhau.com" and s["handle"] == "dave.davhau.com", s

    with subtest("rerun is a no-op"):
        before = pw_hash()
        som.succeed("systemctl restart atproto-pds-accounts.service")
        som.succeed("journalctl -u atproto-pds-accounts -o cat | grep -F 'dave: did:web:dave.davhau.com unchanged'")
        assert pw_hash() == before
        login("Pds1-initialPassw0rd")

    with subtest("/metrics is not served through nginx"):
        som.succeed("curl -sf http://127.0.0.1:2583/metrics >/dev/null")
        som.succeed(
            "test $(curl -s -o /dev/null -w '%{http_code}' -H 'Host: pds.davhau.com' "
            "http://127.0.0.1/metrics) = 404")

    with subtest("a changed var replaces the password and revokes the old one's sessions"):
        old = login("Pds1-initialPassw0rd")
        assert xrpc("com.atproto.server.getSession", token=old["accessJwt"])["did"] == "did:web:dave.davhau.com"
        app = xrpc("com.atproto.server.createAppPassword", {"name": "leaky"}, token=old["accessJwt"])
        login(app["password"])
        som.succeed("printf 'Dave2-NewSecretPassw0rd' > /run/test-vars/atproto-pds-dave-password/password")
        som.succeed("systemctl restart atproto-pds-accounts.service")
        som.succeed("journalctl -u atproto-pds-accounts -o cat | grep -F 'dave: password applied to did:web:dave.davhau.com'")
        # the unit restarts the PDS, which reruns the unit: wait for that
        som.wait_until_succeeds(
            "test $(journalctl -u atproto-pds-accounts -o cat | grep -cF 'dave: did:web:dave.davhau.com unchanged') -ge 2",
            timeout=120)
        som.wait_for_unit("atproto-pds-accounts.service")
        login("Dave2-NewSecretPassw0rd")
        login("Pds1-initialPassw0rd", code=401)
        login(app["password"], code=401)
        for method, tok in (("com.atproto.server.getSession", old["accessJwt"]),
                            ("com.atproto.server.refreshSession", old["refreshJwt"])):
            cmd = (f"curl -s -o /tmp/out -w '%{{http_code}}' -H 'Host: pds.davhau.com' "
                   f"-H 'Authorization: Bearer {tok}' "
                   + ("-X POST " if method.endswith("refreshSession") else "")
                   + f"http://127.0.0.1/xrpc/{method}")
            status = som.succeed(cmd).strip()
            assert status in ("400", "401"), f"{method} with the old session: {status} {som.succeed('cat /tmp/out')}"

    with subtest("a restart of the PDS reruns the unit, no bootstrap code"):
        som.succeed("systemctl restart tranquil-pds.service")
        som.wait_until_succeeds(
            "test $(journalctl -u atproto-pds-accounts -o cat | grep -cF 'dave: did:web:dave.davhau.com unchanged') -ge 3",
            timeout=120)
        som.fail(
            "journalctl -o cat _SYSTEMD_INVOCATION_ID=$(systemctl show -P InvocationID tranquil-pds.service)"
            " | grep -F 'Bootstrap invite code'")
        login("Dave2-NewSecretPassw0rd")

    with subtest("no signup without an invite code"):
        r = xrpc("com.atproto.server.createAccount",
                 {"handle": "eve.davhau.com", "email": "eve@example.com",
                  "password": "Eve1-Passw0rdLong", "didType": "web"}, code=400)
        assert r.get("error") in ("InviteCodeRequired", "InvalidInviteCode"), r

    with subtest("only root and nginx dial the PDS port"):
        som.succeed("curl -sf http://127.0.0.1:2583/xrpc/_health")
        som.fail("runuser -u mallory -- curl -sf --max-time 5 http://127.0.0.1:2583/xrpc/_health")

    with subtest("som's switch to passwordless + SSO keeps a live OAuth grant"):
        out = som.succeed("sso-flow password dave.davhau.com Dave2-NewSecretPassw0rd /root/agave.json")
        for how in ("LOGIN", "SAVED-LOGIN", "DIRECT-LOGIN"):
            assert f"{how} did:web:dave.davhau.com" in out.splitlines(), out
        assert "REFRESHED did:web:dave.davhau.com" in som.succeed("sso-flow refresh /root/agave.json")
        devices = ("runuser -u tranquil-pds -- psql -d tranquil-pds -tAc "
                   "\"SELECT count(*) FROM oauth_account_device WHERE did = 'did:web:dave.davhau.com'\"")
        assert int(som.succeed(devices).strip()) >= 1
        # The accounts unit as som's deploy runs it, with the account now
        # declared passwordless + ssoSubject (a container test can't switch
        # to a specialisation): same script, the new config.
        exec_start = som.succeed("systemctl cat atproto-pds-accounts.service | grep '^ExecStart='")
        script, conf = exec_start.strip().removeprefix("ExecStart=").split()[:2]
        c = json.loads(som.succeed(f"cat {conf}"))
        c["accounts"][0].update(passwordless=True, ssoSubject="dave-sub-0001")
        som.succeed(f"echo '{json.dumps(c)}' > /root/accounts-sso.json")
        out = som.succeed(f"{script} /root/accounts-sso.json")
        print(out)
        assert "dave: did:web:dave.davhau.com has no password" in out, out
        assert "dave: SSO subject pinned to did:web:dave.davhau.com" in out, out
        assert "restarting" not in out, out
        assert pw_hash() == "", pw_hash()
        # a remembered browser no longer picks the account without a credential
        assert som.succeed(devices).strip() == "0"
        for pw in ("Dave2-NewSecretPassw0rd", "Pds1-initialPassw0rd"):
            out = som.succeed(
                "curl -s -o /dev/null -w '%{http_code}' -H 'Host: pds.davhau.com' -H 'Content-Type: application/json' "
                f"--data '{json.dumps({'identifier': 'dave.davhau.com', 'password': pw})}' "
                "http://127.0.0.1/xrpc/com.atproto.server.createSession").strip()
            assert out in ("400", "401"), f"createSession with the old password: {out}"
        out = som.succeed("sso-flow refresh /root/agave.json")
        assert "REFRESHED did:web:dave.davhau.com" in out, out
        # a rerun (every later start) keeps it so
        out = som.succeed(f"{script} /root/accounts-sso.json")
        assert "restarting" not in out, out
        assert "REFRESHED did:web:dave.davhau.com" in som.succeed("sso-flow refresh /root/agave.json")

    def sso_q(sql):
        return sso.succeed(f"runuser -u tranquil-pds -- psql -d tranquil-pds -tAc \"{sql}\"").strip()

    with subtest("sso: the account is created passwordless, its SSO subject pinned"):
        sso.wait_for_unit("atproto-pds-accounts.service", timeout=300)
        journal = sso.succeed("journalctl -u atproto-pds-accounts -o cat")
        assert "dave: created did:web:dave.davhau.com" in journal, journal
        assert "dave: did:web:dave.davhau.com has no password" in journal, journal
        assert "dave: SSO subject pinned to did:web:dave.davhau.com" in journal, journal
        assert sso_q("SELECT password_hash IS NULL AND NOT password_required FROM users"
                     " WHERE did = 'did:web:dave.davhau.com'") == "t"
        assert sso_q("SELECT did || ' ' || provider || ' ' || provider_user_id FROM external_identities ORDER BY did").splitlines() \
            == ["did:web:anna.davhau.com oidc anna-sub-0004", "did:web:dave.davhau.com oidc dave-sub-0001"]
        sso.wait_for_unit("nginx.service")

    with subtest("sso: a further account is made without the bootstrap code, is no admin, leaves no invite code"):
        journal = sso.succeed("journalctl -u atproto-pds-accounts -o cat")
        assert "anna: created did:web:anna.davhau.com" in journal, journal
        assert "anna: did:web:anna.davhau.com has no password" in journal, journal
        assert sso_q("SELECT handle FROM users WHERE is_admin") == "dave.davhau.com"
        assert sso_q("SELECT count(*) FROM invite_codes WHERE NOT COALESCE(disabled, FALSE) AND available_uses > 0") == "0"
        doc = json.loads(sso.succeed("curl -sf -H 'Host: anna.davhau.com' http://127.0.0.1/.well-known/did.json"))
        assert doc["id"] == "did:web:anna.davhau.com", doc
        # an admin flag set behind the declaration goes at the next run, and
        # so does the code of a run that was killed
        sso_q("INSERT INTO invite_codes (code, available_uses, created_by_user, for_account)"
              " SELECT 'declared-left', 1, id, did FROM users WHERE is_admin")
        sso_q("UPDATE users SET is_admin = TRUE WHERE did = 'did:web:anna.davhau.com'")
        sso.succeed("systemctl restart atproto-pds-accounts.service")
        assert sso_q("SELECT handle FROM users WHERE is_admin") == "dave.davhau.com"
        assert sso_q("SELECT available_uses FROM invite_codes WHERE code = 'declared-left'") == "0"

    with subtest("sso: each subject signs in as its own account only"):
        sso.succeed("echo anna-sub-0004 > /run/test-idp-sub")
        out = sso.succeed("sso-flow")
        assert "LOGIN did:web:anna.davhau.com" in out and "did:web:dave" not in out, out
        sso.succeed("echo dave-sub-0001 > /run/test-idp-sub")
        out = sso.succeed("sso-flow")
        assert "LOGIN did:web:dave.davhau.com" in out and "did:web:anna" not in out, out

    with subtest("sso: a full session of another account can't take over the admin's"):
        # anna gets a password for a moment: createSession gives a session
        # without any scope limit, more than an app's OAuth sign-in has
        hashed = sso.succeed("${bcrypt}/bin/python3 -c 'import bcrypt; print(bcrypt.hashpw(b\"Anna1-Passw0rdLong\", bcrypt.gensalt(4)).decode())'").strip()
        sso.succeed("echo \"UPDATE users SET password_hash = '" + hashed.replace("$", "\\$") + "', password_required = TRUE"
                    " WHERE did = 'did:web:anna.davhau.com'\" | runuser -u tranquil-pds -- psql -v ON_ERROR_STOP=1 -d tranquil-pds")

        def call(method, body, token=None):
            auth = f"-H 'Authorization: Bearer {token}' " if token else ""
            out = sso.succeed(
                "curl -s -w '\\n%{http_code}' -H 'Host: pds.davhau.com' -H 'Content-Type: application/json' "
                f"{auth}--data '{json.dumps(body)}' http://127.0.0.1/xrpc/{method}")
            raw, code = out.rsplit("\n", 1)
            print(method, code, raw[:200] if not token is None else "")
            return int(code), json.loads(raw or "{}")

        code, session = call("com.atproto.server.createSession", {"identifier": "anna.davhau.com", "password": "Anna1-Passw0rdLong"})
        assert code == 200 and session["did"] == "did:web:anna.davhau.com", code
        jwt = session["accessJwt"]
        for method, body in (
            ("com.atproto.admin.updateAccountPassword", {"did": "did:web:dave.davhau.com", "password": "Taken1-Over0ver"}),
            ("com.atproto.server.createInviteCode", {"useCount": 1}),
            ("_admin.setAdminStatus", {"did": "did:web:anna.davhau.com", "admin": True}),
        ):
            code, out = call(method, body, jwt)
            assert code in (401, 403), (method, code, out)
        for path in ("_delegation.createDelegatedAccount", "_delegation%2EcreateDelegatedAccount", "/_delegation.createDelegatedAccount"):
            assert sso.succeed(
                "curl -s -o /dev/null -w '%{http_code}' --path-as-is -H 'Host: pds.davhau.com' -H 'Content-Type: application/json' "
                f"-H 'Authorization: Bearer {jwt}' --data '{{\"handle\": \"more\", \"controllerScopes\": \"atproto\"}}' "
                f"'http://127.0.0.1/xrpc/{path}'").strip() == "404", path
        assert sso_q("SELECT count(*) FROM users") == "2"
        assert sso_q("SELECT handle FROM users WHERE is_admin") == "dave.davhau.com"
        assert sso_q("SELECT password_hash IS NULL FROM users WHERE did = 'did:web:dave.davhau.com'") == "t"
        # the next run of the accounts unit takes the password away again
        sso.succeed("systemctl restart atproto-pds-accounts.service")
        assert sso_q("SELECT bool_and(password_hash IS NULL) FROM users") == "t"

    with subtest("sso: no password signs in"):
        for pw in ("", "Pds1-anything0", "x"):
            out = sso.succeed(
                "curl -s -o /dev/null -w '%{http_code}' -H 'Host: pds.davhau.com' -H 'Content-Type: application/json' "
                f"--data '{json.dumps({'identifier': 'dave.davhau.com', 'password': pw})}' "
                "http://127.0.0.1/xrpc/com.atproto.server.createSession").strip()
            assert out in ("400", "401"), f"createSession with {pw!r}: {out}"

    with subtest("sso: the login page lists the provider"):
        r = json.loads(sso.succeed("curl -sf -H 'Host: pds.davhau.com' http://127.0.0.1/oauth/sso/providers"))
        assert [(p["provider"], p["name"]) for p in r["providers"]] == [("oidc", "Pocket ID")], r

    with subtest("sso: an app's atproto sign-in goes through SSO, no password"):
        out = sso.succeed("sso-flow")
        print(out)
        assert "LOGIN did:web:dave.davhau.com" in out, out

    with subtest("sso: another subject at the provider is not Dave"):
        sso.succeed("echo mallory-sub-0002 > /run/test-idp-sub")
        out = sso.succeed("sso-flow")
        print(out)
        assert "REGISTER" in out and "LOGIN" not in out, out
        sso.succeed("echo dave-sub-0001 > /run/test-idp-sub")

    with subtest("sso: a link moved to another subject is put back; reruns are idempotent"):
        sso_q("UPDATE external_identities SET provider_user_id = 'mallory-sub-0002' WHERE did = 'did:web:dave.davhau.com'")
        sso.succeed("echo mallory-sub-0002 > /run/test-idp-sub")
        assert "LOGIN did:web:dave.davhau.com" in sso.succeed("sso-flow")
        sso.succeed("systemctl restart atproto-pds-accounts.service")
        assert sso_q("SELECT provider_user_id FROM external_identities WHERE did = 'did:web:dave.davhau.com'") == "dave-sub-0001"
        assert "REGISTER" in sso.succeed("sso-flow")
        sso.succeed("echo dave-sub-0001 > /run/test-idp-sub")
        assert "LOGIN did:web:dave.davhau.com" in sso.succeed("sso-flow")
        assert sso_q("SELECT count(*) FROM external_identities") == "2"
        assert sso_q("SELECT bool_and(password_hash IS NULL) FROM users") == "t"

    with subtest("sso: login CSRF, a flow finished by another browser's IdP session gives nothing"):
        out = sso.succeed("sso-flow cross-callback")
        print(out)
        assert "ATTACK-REFUSED" in out and "ATTACK-TOKENS" not in out, out

    with subtest("sso: consent for an SSO sign-in only from the browser that signed in"):
        out = sso.succeed("sso-flow cross-consent")
        print(out)
        assert "CONSENT-REFUSED" in out and "ATTACK-TOKENS" not in out, out
        assert "SIGNER-LOGIN did:web:dave.davhau.com" in out, out

    with subtest("sso: a callback without the starting browser's cookie is refused"):
        out = sso.succeed("sso-flow no-cookie-callback")
        print(out)
        assert "NO-COOKIE -> /app/oauth/error" in out and "another" in out, out

    with subtest("sso: sign-up through SSO needs an invite code"):
        users = sso_q("SELECT count(*) FROM users")
        sso.succeed("echo eve-sub-0003 > /run/test-idp-sub")
        out = sso.succeed("sso-flow")
        print(out)
        token = [l.split()[1] for l in out.splitlines() if l.startswith("REGISTER ")][0]
        out = sso.succeed(f"sso-flow register {token} eve.davhau.com")
        print(out)
        assert "REGISTER-STATUS 400" in out and ("InviteCodeRequired" in out or "InvalidInviteCode" in out), out
        assert sso_q("SELECT count(*) FROM users") == users
        assert sso_q("SELECT count(*) FROM external_identities WHERE provider_user_id = 'eve-sub-0003'") == "0"
        sso.succeed("echo dave-sub-0001 > /run/test-idp-sub")

    with subtest("sso: an ID token with a wrong issuer, audience or nonce does not sign in"):
        for bad in ("bad-iss", "bad-aud", "bad-nonce"):
            sso.succeed(f"echo {bad} > /run/test-idp-sub.mode")
            out = sso.succeed("sso-flow")
            print(bad, out)
            assert "REFUSED callback /app/oauth/login?" in out and "LOGIN" not in out, f"{bad}: {out}"
        sso.succeed("rm /run/test-idp-sub.mode")
        assert "LOGIN did:web:dave.davhau.com" in sso.succeed("sso-flow")

    with subtest("sso: a refused sign-up is in the PDS's journal without its request_uri"):
        out = sso.succeed("sso-flow signup-refused").split()
        assert out[:2] == ["SIGNUP-REFUSED", "400"], out
        journal = "journalctl _SYSTEMD_UNIT=tranquil-pds.service -o cat --no-pager"
        sso.wait_until_succeeds(f"{journal} | grep -F 'non-registration OAuth flow'", timeout=30)
        assert out[2] not in sso.succeed(journal), "request_uri in the journal"

    with subtest("sso: no sign-in secret in nginx's logs"):
        # the PDS away: nginx reports a failed upstream; and a page's Referer
        sso.succeed("systemctl stop tranquil-pds.service")
        status = sso.succeed(
            "curl -s -o /dev/null -w '%{http_code}' -H 'Host: pds.davhau.com' "
            "-H 'Referer: https://pds.davhau.com/app/oauth/consent?request_uri=marker-referer' "
            "'http://127.0.0.1/oauth/authorize/redirect?request_uri=marker-uri&code=marker-code'").strip()
        assert status == "502", status
        # another vhost's failed upstream does reach the journal searched below
        sso.succeed("curl -s -o /dev/null -H 'Host: dave.davhau.com' http://127.0.0.1/.well-known/did.json")
        sso.wait_until_succeeds(
            "journalctl _SYSTEMD_UNIT=nginx.service -o cat --no-pager | grep -F 'connect() failed' | grep -F did.json", timeout=30)
        access = sso.succeed("cat /var/log/nginx/access.log").splitlines()
        logs = access + sso.succeed("journalctl _SYSTEMD_UNIT=nginx.service -o cat --no-pager").splitlines()
        leaks = [line for line in logs
                 if any(s in line for s in ("request_uri", "code=", "state=", "token=", "marker-"))]
        assert not leaks, (len(leaks), leaks[:3], leaks[-3:])
        sso.fail("journalctl -u tranquil-pds -o cat --no-pager | grep -F urn:ietf:params:oauth:request_uri:")
        # the sign-ins above are logged, by path
        for path, code in (("/oauth/sso/callback", 303), ("/oauth/authorize/redirect", 303), ("/oauth/authorize/redirect", 502)):
            assert any(f'"GET {path}? HTTP/1.1" {code} ' in line for line in access), (path, code, access[-20:])
        assert any('"https://pds.davhau.com/app/oauth/consent?"' in line for line in access), access[-3:]
  '';
}
