"""atproto-pds-accounts: create the PDS's declared accounts, apply their
password vars (./default.nix has the why).

argv[1]: JSON config (url, unit, self, stateDir, database, dbUser, accounts:
[{name, handle, email, did, admin, passwordless, ssoSubject}]). Each account's
password (unless passwordless) is the systemd credential <name>. Runs as
root after tranquil-pds.service.
"""

import json
import os
import re
import secrets
import subprocess
import sys
import time
import urllib.error
import urllib.request

import bcrypt

cfg = json.load(open(sys.argv[1]))
url = cfg["url"]
# unset when every account is passwordless (no credential to load)
creds = os.environ.get("CREDENTIALS_DIRECTORY", "")


def log(msg):
    print(msg, flush=True)


def xrpc(method, body=None, timeout=30):
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(
        f"{url}/xrpc/{method}",
        data=data,
        headers={"Content-Type": "application/json"} if data else {},
        method="POST" if data else "GET",
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        raw = e.read()
        try:
            return e.code, json.loads(raw)
        except ValueError:
            return e.code, {"raw": raw.decode(errors="replace")}


def wait_healthy(deadline=180):
    end = time.monotonic() + deadline
    while time.monotonic() < end:
        try:
            with urllib.request.urlopen(f"{url}/xrpc/_health", timeout=5) as r:
                if r.status == 200:
                    return
        except (urllib.error.URLError, OSError):
            pass
        time.sleep(1)
    sys.exit(f"{url} not healthy after {deadline}s")


def psql(sql, **params):
    """Run sql as the PDS's database user (peer auth), params as psql
    variables (:'name' in sql quotes them), set on stdin, never in argv
    (every uid on the host reads /proc/*/cmdline)."""
    args = ["runuser", "-u", cfg["dbUser"], "--", "psql", "-d", cfg["database"],
            "-v", "ON_ERROR_STOP=1", "-tAq"]
    pre = ""
    for k, v in params.items():
        # DIDs and bcrypt hashes only: nothing \set would read as a quote,
        # a backslash or another variable.
        if not re.fullmatch(r"[A-Za-z0-9.:$/_-]+", v):
            sys.exit(f"psql param {k}: unexpected characters")
        pre += f"\\set {k} '{v}'\n"
    return subprocess.run(args, input=pre + sql, text=True, check=True,
                          capture_output=True).stdout.strip()


def exists(did):
    return psql("SELECT count(*) FROM users WHERE did = :'did';\n", did=did) == "1"


def bootstrap_code():
    """The invite code tranquil logged at this start (only when it has no
    users); this invocation's journal only."""
    inv = subprocess.run(
        ["systemctl", "show", "-P", "InvocationID", cfg["unit"]],
        text=True, check=True, capture_output=True).stdout.strip()
    end = time.monotonic() + 60
    while time.monotonic() < end:
        out = subprocess.run(
            ["journalctl", "-o", "cat", "--no-pager", f"_SYSTEMD_INVOCATION_ID={inv}"],
            text=True, capture_output=True).stdout
        m = re.search(r"Bootstrap invite code: ([A-Za-z0-9-]+)", re.sub(r"\x1b\[[0-9;]*m", "", out))
        if m:
            return m.group(1)
        time.sleep(1)
    return None


def marker_path(name):
    return os.path.join(cfg["stateDir"], f"{name}.applied")


def secret(password):
    """The bytes bcrypt hashes: the first 72, as the Rust bcrypt crate
    tranquil uses truncates (Python's bcrypt raises on longer input)."""
    return password.encode()[:72]


def applied(name, password):
    try:
        h = open(marker_path(name), "rb").read().strip()
    except FileNotFoundError:
        return False
    try:
        return bcrypt.checkpw(secret(password), h)
    except ValueError:
        return False


def mark(name, password):
    tmp = marker_path(name) + ".tmp"
    with open(tmp, "wb") as f:
        f.write(bcrypt.hashpw(secret(password), bcrypt.gensalt()))
    os.replace(tmp, marker_path(name))


def pin_sso(name, did, sub):
    """Make (did, oidc, sub) the account's only oidc link and sub's only
    account: drop every other oidc row of either, add the pinned one."""
    out = psql("BEGIN;\n"
               "DELETE FROM external_identities WHERE provider = 'oidc'"
               " AND (did = :'did' OR provider_user_id = :'sub')"
               " AND NOT (did = :'did' AND provider_user_id = :'sub');\n"
               "INSERT INTO external_identities (did, provider, provider_user_id)"
               " VALUES (:'did', 'oidc', :'sub')"
               " ON CONFLICT (provider, provider_user_id) DO NOTHING;\n"
               "SELECT count(*) FROM external_identities WHERE provider = 'oidc'"
               " AND did = :'did' AND provider_user_id = :'sub';\n"
               "COMMIT;\n", did=did, sub=sub)
    if out != "1":
        log(f"{name}: SSO link for {did} not in place ({out})")
        return False
    log(f"{name}: SSO subject pinned to {did}")
    return True


def make_passwordless(name, did):
    """No password: tranquil's own "remove password" columns. The first
    time also drops app passwords (password-like credentials) and the
    remembered OAuth devices (a browser that once ticked "remember" would
    otherwise pick the account again with no credential at all). OAuth
    grants (Agave's) stay."""
    out = psql("BEGIN;\n"
               "DELETE FROM app_passwords WHERE user_id = (SELECT id FROM users"
               " WHERE did = :'did' AND password_hash IS NOT NULL);\n"
               "DELETE FROM oauth_account_device WHERE did = :'did' AND EXISTS"
               " (SELECT 1 FROM users WHERE did = :'did' AND password_hash IS NOT NULL);\n"
               "UPDATE users SET password_hash = NULL, password_required = FALSE"
               " WHERE did = :'did';\n"
               "SELECT count(*) FROM users WHERE did = :'did'"
               " AND password_hash IS NULL AND NOT password_required;\n"
               "COMMIT;\n", did=did)
    if out != "1":
        log(f"{name}: making {did} passwordless matched {out}")
        return False
    # A later switch back to a password var must write it again.
    if os.path.exists(marker_path(name)):
        os.remove(marker_path(name))
    log(f"{name}: {did} has no password")
    return True


def own_code(did):
    """An invite code for one use, as tranquil's createInviteCode writes it."""
    code = f"declared-{secrets.token_hex(20)}"
    out = psql("INSERT INTO invite_codes (code, available_uses, created_by_user, for_account)"
               " SELECT :'code', 1, id, :'did' FROM users ORDER BY is_admin DESC, id LIMIT 1"
               " RETURNING 1;\n", code=code, did=did)
    return code if out == "1" else None


def create(a, password):
    """createAccount with an invite code: the bootstrap one on an empty PDS
    (that account becomes the PDS's admin), else one made for this account
    and disabled again whatever happens."""
    name, did = a["name"], a["did"]
    if psql("SELECT count(*) FROM users;\n") == "0":
        code = bootstrap_code()
        own = False
    else:
        code = own_code(did)
        own = True
    if code is None:
        log(f"{name}: {did} missing and no invite code to make it with")
        return False
    try:
        return create_with(a, password, code)
    finally:
        if own:
            psql("UPDATE invite_codes SET disabled = TRUE, available_uses = 0"
                 " WHERE code = :'code';\n", code=code)


def create_with(a, password, code):
    name, did = a["name"], a["did"]
    status, body = xrpc("com.atproto.server.createAccount", {
        "handle": a["handle"],
        "email": a["email"],
        "password": password,
        "inviteCode": code,
        "didType": "web",
    })
    if status != 200 or body.get("did") != did:
        log(f"{name}: createAccount failed: {status} {body.get('error')} {body.get('message')}")
        return False
    log(f"{name}: created {did}")
    return True


def apply_password(name, did, password):
    """Write a changed password var; returns None (unchanged), True
    (applied, ways in revoked) or False (failed)."""
    if applied(name, password):
        log(f"{name}: {did} unchanged")
        return None
    h = bcrypt.hashpw(secret(password), bcrypt.gensalt(12)).decode()
    # A changed var may be a leaked password's rotation: cut every way
    # in made with the old one too (sessions, OAuth grants, remembered
    # OAuth devices, which sign in again without the password, pending
    # authorizations, app passwords), more than tranquil's own reset
    # (sessions only). Passkeys and TOTP stay: they are the owner's.
    n = psql("BEGIN;\n"
             "DELETE FROM session_tokens WHERE did = :'did';\n"
             "DELETE FROM oauth_token WHERE did = :'did';\n"
             "DELETE FROM oauth_account_device WHERE did = :'did';\n"
             "DELETE FROM oauth_authorization_request WHERE did = :'did';\n"
             "DELETE FROM app_passwords WHERE user_id = (SELECT id FROM users WHERE did = :'did');\n"
             "WITH u AS (UPDATE users SET password_hash = :'hash', password_required = TRUE"
             " WHERE did = :'did' RETURNING 1)"
             " SELECT count(*) FROM u;\n"
             "COMMIT;\n", hash=h, did=did)
    if n != "1":
        log(f"{name}: password update matched {n} rows")
        return False
    mark(name, password)
    log(f"{name}: password applied to {did}, its sessions, OAuth tokens and devices and app passwords revoked")
    return True


def main():
    wait_healthy()
    failed = False
    revoked = False
    # of a run that was killed before it could disable its code
    psql("UPDATE invite_codes SET disabled = TRUE, available_uses = 0"
         " WHERE code LIKE 'declared-%' AND available_uses > 0;\n")
    # the admin first: on an empty PDS the first account becomes it
    for a in sorted(cfg["accounts"], key=lambda a: not a["admin"]):
        name, did = a["name"], a["did"]
        if a["passwordless"]:
            # createAccount wants one; it is removed right after.
            password = "Pds1-" + secrets.token_hex(24)
        else:
            password = open(os.path.join(creds, name)).read().strip()
        if not exists(did):
            if not create(a, password):
                failed = True
                continue
            if not a["passwordless"]:
                mark(name, password)
        elif not a["passwordless"]:
            r = apply_password(name, did, password)
            if r is False:
                failed = True
                continue
            revoked = revoked or r is True
        if a["passwordless"] and not make_passwordless(name, did):
            failed = True
        psql("UPDATE users SET is_admin = :'admin' WHERE did = :'did'"
             " AND is_admin <> :'admin';\n", did=did, admin="true" if a["admin"] else "false")
        if a["ssoSubject"] is None:
            # Declared accounts get exactly the links the config names.
            psql("DELETE FROM external_identities WHERE provider = 'oidc' AND did = :'did';\n", did=did)
        elif not pin_sso(name, did, a["ssoSubject"]):
            failed = True
    if revoked:
        # tranquil caches a session as valid for 60 s (ripple, in memory):
        # a restart drops that. It restarts this unit too (Requires=), so
        # not from in here (that would cancel this run): a transient unit
        # ordered after this one does it; the rerun finds every var applied.
        log(f"restarting {cfg['unit']} to drop its session cache")
        subprocess.run(["systemd-run", "--no-block", "--collect", "--quiet",
                        "-p", f"After={cfg['self']}",
                        "systemctl", "restart", cfg["unit"]], check=True)
    sys.exit(1 if failed else 0)


main()
