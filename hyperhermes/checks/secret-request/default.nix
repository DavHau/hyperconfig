# Generic secrets (modules/vault-request/plugin/secret_tools.py, the broker's
# secrets store modules/core/vault_secrets.py) end to end, in one container:
# dex with alice and bob, both agents' gateways and dashboards behind nginx
# (local mode), a scripted model (./fake-llm.py) that records every request it
# gets, and a fake HTTPS API (./api.py) at api.test with a test CA in the
# host's trust store.
#
#  - the masked field: a turn on alice's dashboard chat (./client.py, signed in
#    as the desktop apps are) calls secret_request; the chat gets hermes'
#    masked `secret` request (what the dashboard's chat, Hermes Desktop and
#    Hermes One render as a password field) and answers it. The result says
#    "stored", never the value; the value is in alice's vault broker, not in
#    the profile's .env nor anywhere alice's uid can read;
#  - use: secret_http with {{secret:demo-token}} gets 200 from api.test; the
#    API's echo of the header comes back masked; another host, plain http
#    and a redirect off the host are refused or not followed; secret_exec is
#    refused for a secret without exec;
#  - exec: a secret requested with exec=true reaches a command's environment;
#    its output (raw and base64) comes back masked; a terminal `cat` of a file
#    the command wrote is masked too (the profile-wide redaction);
#  - action=generate makes and stores a password the agent sets itself: used by
#    secret_exec, in no result, and an existing name is refused, also at the
#    broker (the owner's value stays); its hosts and exec limits hold; the
#    owner's page and root's hermes-vault show it (audited), never a secret
#    the owner gave; the delete confirmation names the only copy;
#  - store on secret_exec and secret_http: an issued key goes into the vault,
#    is in no result, and works; a taken name is refused before anything runs
#    (more cases, without a container: ../secret-tools);
#  - Cancel stores nothing;
#  - the link (Telegram etc.): via=link gives a one-time link to the
#    vault-request page; alice opens it signed in and sends the value (cross-
#    site post, empty value, an extra field refused; single use); `wait`
#    reports it stored and secret_http uses it;
#  - refusals: alice's uid (a terminal command, a script) gets no value from
#    her broker (only the gateway's process may resolve); bob's uid cannot
#    talk to alice's broker; bob's agent has no such secret;
#  - the owner's vault page lists the secrets (name, host, last use, never the
#    value), renames and deletes one (audited); root's hermes-vault
#    secret-import moves a token in from stdin;
#  - a profile created while the gateway runs gets the plugin and skill
#    settings within seconds (the tax-profile incident);
#  - nowhere else: no value in anything the model was sent, state.db, the
#    request files, hermes' logs, the journal, nginx's logs, alice's home and
#    state dir.
{
  pkgs,
  self,
  hermesPackage,
}:
let
  inherit (pkgs) lib;
  hlib = self.lib;
  domain = "hermes.localhost";
  port = 8473;
  llmPort = 9999;
  record = "/var/lib/fake-llm/record";
  apiLog = "/var/lib/fake-api/log";
  secrets = "/var/lib/secret-request-secrets";
  origin = agent: "http://${agent}.${domain}:${toString port}";
  frontDoor = "front.localhost";
  front = "http://${frontDoor}:${toString port}";
  home = "${hlib.stateDir "alice"}/.hermes";
  python = pkgs.python3.withPackages (ps: [
    ps.bcrypt
    ps.requests
    ps.websockets
  ]);
  # A test CA and api.test's certificate, made at build time (no secret: test only).
  testCerts = pkgs.runCommand "secret-request-test-certs" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    mkdir $out
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=test-ca \
      -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign \
      -keyout $out/ca.key -out $out/ca.crt
    openssl req -newkey rsa:2048 -nodes -subj /CN=api.test -keyout $out/api.key -out $out/api.csr
    printf 'subjectAltName=DNS:api.test,DNS:other.test\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\nbasicConstraints=CA:FALSE\nauthorityKeyIdentifier=keyid\nsubjectKeyIdentifier=hash\n' > ext
    openssl x509 -req -in $out/api.csr -CA $out/ca.crt -CAkey $out/ca.key -CAcreateserial \
      -days 3650 -extfile ext -out $out/api.crt
  '';
  # Long random-looking values, built at test time so this file holds none.
  mkValue = prefix: "${prefix}$(head -c 18 /dev/urandom | od -An -tx1 | tr -d ' \\n')";
in
pkgs.testers.runNixOSTest {
  name = "hyperhermes-secret-request";

  containers.machine = {
    imports = [
      self.nixosModules.default
      ../container-pam.nix
    ];
    environment.systemPackages = [
      pkgs.curl
      pkgs.sqlite
      python
    ];
    security.pki.certificateFiles = [ "${testCerts}/ca.crt" ];
    networking.hosts."127.0.0.1" = [
      "api.test"
      "other.test"
      "evil.test"
    ];

    services.hyperhermes = {
      package = hermesPackage;
      pythonPackages = _: [ ];
      initialModel = {
        provider = "custom";
        base_url = "http://127.0.0.1:${toString llmPort}/v1";
        default = "fake-model";
      };
      agents = {
        alice = {
          uid = 1001;
          environment.OPENAI_BASE_URL = "http://127.0.0.1:${toString llmPort}/v1";
          secretEnv.OPENAI_API_KEY = "${secrets}/openai";
        };
        bob.uid = 1002;
      };
      exposure.enable = true;
      sso = {
        enable = true;
        accounts = {
          alice = "alice";
          bob = "bob";
        };
        clients = lib.genAttrs [ "hermes" "hermes-alice" "hermes-bob" ] (id: {
          secretFile = "${secrets}/${id}";
        });
        frontDoor = {
          host = frontDoor;
          cookieSecretFile = "${secrets}/front-door-cookie";
        };
        dex.users = lib.genAttrs [ "alice" "bob" ] (account: {
          passwordHashFile = "${secrets}/${account}.hash";
        });
      };
      dashboards.enable = true;
    };

    systemd.services = {
      secret-request-secrets = {
        wantedBy = [ "multi-user.target" ];
        before = [
          "dex.service"
          "oauth2-proxy.service"
          "hermes-agent-alice.service"
          "hermes-agent-bob.service"
        ];
        requiredBy = [
          "dex.service"
          "oauth2-proxy.service"
        ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          install -d -m 700 ${secrets}
          echo -n 0123456789abcdef0123456789abcdef > ${secrets}/front-door-cookie
          for id in hermes hermes-alice hermes-bob; do
            echo -n "client-secret-$id" > ${secrets}/$id
          done
          echo -n fake-key > ${secrets}/openai
          for user in alice bob; do
            ${python}/bin/python3 -c "import bcrypt; print(bcrypt.hashpw(b'$user-password', bcrypt.gensalt(10)).decode())" \
              > ${secrets}/$user.hash
          done
        '';
      };
      fake-llm = {
        wantedBy = [ "multi-user.target" ];
        before = [ "hermes-dashboard-alice.service" ];
        serviceConfig = {
          StateDirectory = "fake-llm";
          ExecStart = "${pkgs.python3}/bin/python3 ${./fake-llm.py} ${toString llmPort} ${record}";
        };
      };
      fake-api = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          StateDirectory = "fake-api";
          ExecStartPre = "${pkgs.coreutils}/bin/touch /run/api-expected";
          ExecStart = "${pkgs.python3}/bin/python3 ${./api.py} 443 ${testCerts}/api.crt ${testCerts}/api.key ${apiLog}";
        };
      };
      hermes-dashboard-alice.after = [
        "dex.service"
        "nginx.service"
      ];
      hermes-dashboard-bob.after = [
        "dex.service"
        "nginx.service"
      ];
    };
  };

  testScript = ''
    import hashlib
    import json
    import shlex

    def client(*args, value=""):
        out = machine.succeed(
            f"TOKEN_CACHE=/root/alice-bearer SECRET_VALUE={shlex.quote(value)} timeout 600 ${python}/bin/python3 ${./client.py} "
            f"${origin "alice"} alice@${domain} alice-password {' '.join(shlex.quote(a) for a in args)}"
        )
        print(out)
        return json.loads(out.strip().splitlines()[-1])

    def result_of(out, name):
        res = [r for r in out["results"] if r.get("name") in (name, "tool_call")]
        assert res, out
        r = res[-1]["result"]
        r = r if isinstance(r, dict) else json.loads(r)
        # through hermes' tool_call bridge: the one call's own result
        if isinstance(r, dict) and "results" in r and isinstance(r["results"], list):
            inner = r["results"][-1]
            inner = inner.get("result", inner) if isinstance(inner, dict) else inner
            r = inner if isinstance(inner, dict) else json.loads(inner)
        return r

    def raw(user, request):
        return json.loads(machine.succeed(
            f"runuser -u {user} -- ${pkgs.python3}/bin/python3 ${./raw.py} /run/hermes-vault/alice.sock "
            + shlex.quote(json.dumps(request))).strip().splitlines()[-1])

    start_all()
    machine.wait_for_unit("dex.service")
    machine.wait_for_unit("nginx.service")
    machine.wait_for_unit("fake-api.service")
    for agent in ("alice", "bob"):
        machine.wait_until_succeeds(f"test -L ${hlib.stateRoot}/{agent}/state/.hermes/plugins/vault-request", timeout=180)
        machine.wait_for_unit(f"hermes-dashboard-{agent}.service")
        machine.wait_until_succeeds(f"curl -sf http://{agent}.${domain}:${toString port}/api/status", timeout=180)

    value1 = machine.succeed("echo -n ${mkValue "sk-live-"}").strip()
    value2 = machine.succeed("echo -n ${mkValue "lnk-"}").strip()
    value3 = machine.succeed("echo -n ${mkValue "cli-"}").strip()
    issued = machine.succeed("echo -n ${mkValue "iss-"}").strip()
    machine.succeed(f"printf %s {shlex.quote(issued)} > /run/api-issued")
    assert len(value1) > 30

    with subtest("the skill and the system-prompt rule reach the agent"):
        managed = machine.succeed("systemctl show -p Environment hermes-agent-alice")
        managed_dir = [w.split("=", 1)[1] for w in managed.split() if w.startswith("HERMES_MANAGED_DIR=")][0]
        assert "agent-skill-secret-request" in machine.succeed(f"cat {managed_dir}/config.yaml")
        machine.succeed("test -s ${hlib.skillsRoot}/alice/agent-skill-secret-request/secret-request/SKILL.md")

    with subtest("the masked field: stored in the broker, never in the result or the .env"):
        out = client("ask", "answer", "ASK demo-token api.test", value=value1)
        assert out["request"]["env_var"] == "SECRET_DEMO_TOKEN", out
        assert out["request"]["metadata"]["tool"] == "secret_request", out
        assert "api.test" in out["request"]["prompt"], out
        assert value1 not in json.dumps(out), out
        r = result_of(out, "secret_request")
        assert r["state"] == "done" and r["stored"] == "demo-token" and r["hosts"] == ["api.test"], r
        machine.fail(f"grep -rqF {shlex.quote(value1)} ${home}")
        machine.succeed("test -s /var/lib/private/hermes-vault/alice/home/secrets/secrets.json.enc")
        machine.fail(f"grep -rqF {shlex.quote(value1)} /var/lib/private/hermes-vault")
        session = out["session"]

    with subtest("secret_http uses it, host-pinned; the reply is masked"):
        machine.succeed(f"printf %s {shlex.quote(value1)} > /run/api-expected")
        ok = result_of(client("send", session, "HTTP https://api.test/whoami demo-token"), "secret_http")
        assert ok["success"] and ok["status"] == 200 and '"ok"' in ok["body"], ok
        echo = client("send", session, "HTTP https://api.test/echo demo-token")
        assert value1 not in json.dumps(echo), echo
        r = result_of(echo, "secret_http")
        assert "«secret»demo-token" in r["body"], r
        saved = result_of(client("send", session, "TOOL secret_http " + json.dumps(
            {"url": "https://api.test/echo", "headers": {"Authorization": "Bearer {{secret:demo-token}}"},
             "save_to": "/tmp/echo.json"})), "secret_http")
        assert saved["saved_to"] == "/tmp/echo.json", saved
        assert machine.succeed("stat -c '%U %a' /tmp/echo.json").strip() == "alice 600"
        machine.fail(f"grep -qF {shlex.quote(value1)} /tmp/echo.json")
        machine.succeed("grep -qF '«secret»demo-token' /tmp/echo.json")
        other = result_of(client("send", session, "HTTP https://other.test/whoami demo-token"), "secret_http")
        assert not other["success"] and "may only be sent to api.test" in other["error"], other
        plain = result_of(client("send", session, "HTTP http://api.test/whoami demo-token"), "secret_http")
        assert not plain["success"], plain
        redirect = result_of(client("send", session, "HTTP https://api.test/redirect demo-token"), "secret_http")
        assert redirect["status"] == 302 and "not followed" in redirect["note"], redirect
        assert "evil.test" not in machine.succeed("cat ${apiLog} | ${pkgs.jq}/bin/jq -r .host | sort -u")
        noexec = result_of(client("send", session, "EXEC demo-token echo $TOKEN"), "secret_exec")
        assert not noexec["success"] and "may not be put into a command" in noexec["error"], noexec

    with subtest("exec=true: a command gets it, its output and later reads are masked"):
        out = client("ask", "answer", "ASK cli-token - exec", value=value3)
        assert result_of(out, "secret_request")["exec"] is True
        run = client("send", out["session"],
                     "EXEC cli-token echo raw=$TOKEN; printf %s \"$TOKEN\" | base64; printf %s \"$TOKEN\" > /tmp/leak; echo len=''${#TOKEN}")
        assert value3 not in json.dumps(run), run
        r = result_of(run, "secret_exec")
        assert r["exit_code"] == 0 and f"len={len(value3)}" in r["stdout"] and "raw=«secret»cli-token" in r["stdout"], r
        cat = client("send", out["session"], "RUN cat /tmp/leak")
        assert value3 not in json.dumps(cat), cat
        machine.succeed("rm -f /tmp/leak")

    with subtest("generate: the agent's own credential, stored without anyone seeing it"):
        ask = {"action": "generate", "name": "made-password", "description": "Admin password of a demo service", "exec": True}
        out = client("send", session, "TOOL secret_request " + json.dumps(ask))
        r = result_of(out, "secret_request")
        assert r["success"] and r["state"] == "done" and r["stored"] == "made-password" and r["exec"] is True, r
        run = client("send", session, "EXEC made-password echo raw=$TOKEN len=''${#TOKEN}; printf %s \"$TOKEN\" > /tmp/made")
        r = result_of(run, "secret_exec")
        assert "raw=«secret»made-password len=40" in r["stdout"], r
        made = machine.succeed("cat /tmp/made; rm -f /tmp/made")
        assert len(made) == 40 and made.isalnum(), len(made)
        assert made not in json.dumps([out, run])
        again = result_of(client("send", session, "TOOL secret_request " + json.dumps(ask)), "secret_request")
        assert not again["success"] and "exists already" in again["error"], again
        same = result_of(client("send", session, "EXEC made-password printf %s \"$TOKEN\" | sha256sum"), "secret_exec")
        assert hashlib.sha256(made.encode()).hexdigest() in same["stdout"], same
        # an owner's secret of that name is not touched either, and hosts-only means hosts only
        taken = result_of(client("send", session, "TOOL secret_request " + json.dumps(ask | {"name": "demo-token"})), "secret_request")
        assert not taken["success"] and "exists already" in taken["error"], taken
        ok = result_of(client("send", session, "HTTP https://api.test/whoami demo-token"), "secret_http")
        assert ok["status"] == 200 and '"ok"' in ok["body"], ok
        web = {"action": "generate", "name": "made-web", "description": "d", "hosts": ["api.test"], "length": 20, "charset": "symbols"}
        r = result_of(client("send", session, "TOOL secret_request " + json.dumps(web)), "secret_request")
        assert r["success"] and r["exec"] is False and r["length"] == 20, r
        r = result_of(client("send", session, "EXEC made-web echo $TOKEN"), "secret_exec")
        assert not r["success"] and "may not be put into a command" in r["error"], r
        r = result_of(client("send", session, "HTTP https://other.test/whoami made-web"), "secret_http")
        assert not r["success"] and "may only be sent to api.test" in r["error"], r
        r = result_of(client("send", session, "TOOL secret_request " + json.dumps(web | {"name": "made-text", "exec": "false"})), "secret_request")
        assert not r["success"] or r["exec"] is False, r  # hermes turns the text into a boolean first
        machine.fail(f"grep -rqF {shlex.quote(made)} ${home}")

    with subtest("store: a key a service issues goes into the vault, not to the agent"):
        store = {"name": "issued-key", "description": "Key of the demo API", "hosts": ["api.test"], "json_pointer": "/data/0/key"}
        create = {"method": "POST", "url": "https://api.test/keys", "body": "{}",
                  "headers": {"Authorization": "Bearer {{secret:demo-token}}"}, "store": store}
        out = client("send", session, "TOOL secret_http " + json.dumps(create))
        r = result_of(out, "secret_http")
        assert r["success"] and r["status"] == 201 and r["stored"] == "issued-key" and r["characters"] == len(issued), r
        assert issued not in json.dumps(out), "the issued key is in the result"
        machine.succeed("cp /run/api-issued /run/api-expected")
        ok = result_of(client("send", session, "HTTP https://api.test/whoami issued-key"), "secret_http")
        assert ok["status"] == 200 and '"ok"' in ok["body"], ok
        machine.succeed(f"printf %s {shlex.quote(value1)} > /run/api-expected")
        # a command's output, with a stored secret in its environment; a taken name: nothing runs
        run = {"env": {"TOKEN": "made-password"}, "command": "touch /tmp/ran; printf 'cap-%s' \"$(printf %s \"$TOKEN\" | sha256sum | cut -c1-40)\"",
               "store": {"name": "command-key", "description": "d", "exec": True}}
        out = client("send", session, "TOOL secret_exec " + json.dumps(run))
        r = result_of(out, "secret_exec")
        captured = "cap-" + hashlib.sha256(made.encode()).hexdigest()[:40]
        assert r["success"] and r["stored"] == "command-key" and r["characters"] == 44 and captured not in json.dumps(out), r
        r = result_of(client("send", session, "EXEC command-key printf %s \"$TOKEN\" | sha256sum"), "secret_exec")
        assert hashlib.sha256(captured.encode()).hexdigest() in r["stdout"], r
        machine.succeed("rm /tmp/ran")
        r = result_of(client("send", session, "TOOL secret_exec " + json.dumps(run)), "secret_exec")
        assert not r["success"] and "nothing was run" in r["error"], r
        machine.fail("test -e /tmp/ran")

    with subtest("cancel stores nothing"):
        r = result_of(client("ask", "cancel", "ASK cancelled-token api.test"), "secret_request")
        assert r["state"] == "not_entered", r
        names = {s["name"] for s in raw("alice", {"op": "secret_list", "home": "${home}"})["result"]}
        assert "cancelled-token" not in names, names

    with subtest("the link (no masked field): the vault-request page"):
        out = client("ask", "none", "ASK link-token api.test link")
        r = result_of(out, "secret_request")
        assert r["state"] == "pending" and r["link"].startswith("${origin "alice"}/vault/"), r
        rid = r["request_id"]
        page = machine.succeed(
            f"${python}/bin/python3 ${./page.py} ${origin "alice"} alice@${domain} alice-password {rid} {shlex.quote(value2)}")
        print(page)
        assert value2 not in page
        done = result_of(client("send", out["session"], f"WAIT {rid}"), "secret_request")
        assert done["state"] == "done" and done["stored"] == "link-token", done
        machine.succeed(f"printf %s {shlex.quote(value2)} > /run/api-expected")
        ok = result_of(client("send", out["session"], "HTTP https://api.test/whoami link-token"), "secret_http")
        assert ok["status"] == 200, ok

    with subtest("only the gateway's process gets a value; other uids nothing"):
        for user in ("alice", "bob", "root"):
            r = raw(user, {"op": "secret_resolve", "home": "${home}", "name": "demo-token", "use": "http", "host": "api.test"})
            assert not r["ok"], (user, r)
            assert value1 not in json.dumps(r)
        listed = raw("alice", {"op": "secret_list", "home": "${home}"})
        assert listed["ok"] and {s["name"] for s in listed["result"]} == {"demo-token", "cli-token", "link-token", "made-password", "made-web", "made-text", "issued-key", "command-key"}, listed
        assert value1 not in json.dumps(listed)
        # where each came from is the broker's finding, not the caller's claim
        vias = {s["name"]: s["via"] for s in listed["result"]}
        assert vias == {"demo-token": "chat", "cli-token": "chat", "link-token": "link", "made-password": "generated", "made-web": "generated", "made-text": "generated",
                        "issued-key": "captured", "command-key": "captured"}, vias
        planted = raw("alice", {"op": "secret_put", "home": "${home}", "name": "planted-token", "value": "x" * 20,
                                "hosts": ["api.test"], "via": "link", "description": "d"})
        assert planted["ok"] and planted["result"]["via"] == "agent", planted
        assert raw("alice", {"op": "secret_remove", "home": "${home}", "name": "planted-token"})["result"] is True
        # only the gateway may say "generated", and nothing replaces what it made
        for op, name, why in (("secret_create", "planted-new", "only the agent's gateway or dashboard"),
                              ("secret_check", "planted-new", "only the agent's gateway or dashboard"),
                              ("secret_put", "made-password", "only copy")):
            r = raw("alice", {"op": op, "home": "${home}", "name": name, "value": "y" * 20, "exec": True,
                              "via": "generated", "put_id": "0" * 32, "description": "d"})
            assert not r["ok"] and why in r["error"], (op, r)
        r = raw("alice", {"op": "secret_put", "home": "${home}", "name": "text-exec", "value": "y" * 20, "exec": "false", "hosts": ["api.test"]})
        assert not r["ok"] and "boolean" in r["error"], r
        # bob's own agent knows nothing of alice's secrets
        machine.fail("runuser -u bob -- test -r /var/lib/private/hermes-vault/alice")
        journal = machine.succeed("journalctl -u hermes-vault-alice -o cat")
        assert "secret-resolve demo-token use=http host=api.test" in journal, journal
        assert "REFUSED secret-resolve demo-token" in journal, journal

    with subtest("the owner's page lists, renames and deletes; root imports from stdin"):
        machine.succeed("systemctl start hermes-vault-owner-alice.socket")
        page = machine.succeed("curl -s -H 'X-Hermes-Account: alice' --unix-socket /run/hermes-vault-owner/alice.sock http://x/vault/alice/")
        assert "demo-token" in page and "api.test" in page and "+ commands" in page, page
        for v in (value1, value2, value3, made, issued, captured):
            assert v not in page
        assert "your agent (generated)" in page and "only copy" in page, page
        machine.succeed(f"printf %s {shlex.quote(value2)}x | hermes-vault alice secret-import imported-token --host api.test --description 'moved from a file'")
        listed = raw("alice", {"op": "secret_list", "home": "${home}"})
        imported = [s for s in listed["result"] if s["name"] == "imported-token"]
        assert imported and imported[0]["via"] == "import" and imported[0]["hosts"] == ["api.test"], listed
        machine.fail("runuser -u alice -- hermes-vault alice secret-import x --host api.test < /dev/null")
        # rename / delete through the page's own handler (the page's form path is covered by the
        # vault-request check's owner.py; here the broker's owner ops and their audit lines)
        import re as _re
        found = _re.search(r'name="token" value="([^"]+)"', page)
        assert found, page
        token = found.group(1)
        def post(data):
            return machine.succeed(
                "curl -s -H 'X-Hermes-Account: alice' -H 'Sec-Fetch-Site: same-origin' "
                "--unix-socket /run/hermes-vault-owner/alice.sock http://x/vault/alice/ "
                + " ".join(f"--data-urlencode {shlex.quote(k + '=' + v)}" for k, v in data.items()))
        # what the agent made can be shown, what the owner gave cannot
        for name, value in (("made-password", made), ("issued-key", issued)):
            assert value in post({"token": token, "store": "home", "name": name, "action": "secret-reveal"}), name
        for name, value in (("demo-token", value1), ("link-token", value2), ("imported-token", value2 + "x")):
            shown = post({"token": token, "store": "home", "name": name, "action": "secret-reveal"})
            assert value not in shown and "only a secret the agent" in shown, (name, shown)
            code, text = machine.execute(f"hermes-vault alice show secret:{name} 2>&1")
            assert code != 0 and value not in text, (name, code)
        assert "This is the only copy" in post({"token": token, "store": "home", "name": "made-password", "action": "secret-delete"})
        assert "This is the only copy" not in post({"token": token, "store": "home", "name": "demo-token", "action": "secret-delete"})
        assert f"value:    {made}\n" in machine.succeed("hermes-vault alice show made-password")
        listing = machine.succeed("hermes-vault alice list")
        assert "made-password" in listing and "demo-token" in listing and made not in listing and value1 not in listing, listing
        machine.wait_until_succeeds("journalctl -t hermes-vault-alice _UID=0 -o cat | grep -q 'owner-secret-reveal made-password kind=secret store=home account=root via=cli'")
        assert machine.succeed("find /var/lib/private/hermes-vault/alice -user root").strip() == ""
        # the hourly cap of the password reveals (30) counts these too
        for _ in range(40):
            last = post({"token": token, "store": "home", "name": "made-password", "action": "secret-reveal"})
            if made not in last:
                break
        assert "too many password reveals" in last, "no cap on secret reveals"
        # a damaged store is said, and does not end root's listing
        store = "/var/lib/private/hermes-vault/alice/home/secrets/secrets.json.enc"
        machine.succeed(f"cat {store} > /root/secrets.bak; printf broken > {store}")
        broken = machine.succeed("hermes-vault alice list 2>&1")
        assert "could not be read" in broken and "Traceback" not in broken, broken
        machine.succeed(f"cat /root/secrets.bak > {store}; rm /root/secrets.bak; hermes-vault alice list | grep -q made-password")
        renamed = post({"token": token, "store": "home", "name": "imported-token", "action": "secret-rename", "new_name": "wise-like-token"})
        assert "Renamed to wise-like-token" in renamed, renamed
        confirm = post({"token": token, "store": "home", "name": "wise-like-token", "action": "secret-delete"})
        assert "Delete the secret wise-like-token?" in confirm, confirm
        gone = post({"token": token, "store": "home", "name": "wise-like-token", "action": "secret-delete", "confirm": "yes"})
        assert "Deleted." in gone, gone
        journal = machine.succeed("journalctl -u hermes-vault-alice -o cat")
        assert "owner-secret-rename imported-token kind=secret store=home account=alice via=page" in journal, journal
        assert "owner-secret-delete wise-like-token kind=secret store=home account=alice via=page removed=True" in journal, journal
        assert "owner-secret-reveal made-password kind=secret store=home account=alice via=page" in journal, journal
        # the agent cannot use the owner ops
        for user in ("alice", "root"):
            r = raw(user, {"op": "owner_secret_reveal", "account": "alice", "store": "home", "name": "made-password"})
            assert r == {"ok": False, "error": "only the owner's vault page may do this"}, user
        assert raw("alice", {"op": "owner_secrets", "account": "alice"}) == {"ok": False, "error": "only the owner's vault page may do this"}

    with subtest("a profile created while the gateway runs gets the plugin and the skills"):
        machine.succeed("runuser -u alice -- mkdir -p ${home}/profiles/tax.staging")
        machine.succeed("runuser -u alice -- sh -c 'printf \"model: {}\\nplugins: {}\\nskills: {}\\n\" > ${home}/profiles/tax.staging/config.yaml'")
        machine.succeed("runuser -u alice -- mv ${home}/profiles/tax.staging ${home}/profiles/tax")
        machine.wait_until_succeeds("grep -q vault-request ${home}/profiles/tax/config.yaml", timeout=30)
        machine.wait_until_succeeds("grep -q agent-skill-secret-request ${home}/profiles/tax/config.yaml", timeout=30)
        machine.succeed("test -L ${home}/profiles/tax/plugins/vault-request")

    with subtest("no value anywhere but the broker and the API"):
        machine.succeed("test -s ${record}")
        machine.succeed("sqlite3 -readonly 'file:${home}/state.db?mode=ro' .dump > /tmp/dump.sql && test -s /tmp/dump.sql")
        machine.succeed("journalctl -o cat > /tmp/journal && test -s /tmp/journal")
        machine.succeed("test -s /var/log/nginx/access.log")
        for v in (value1, value2, value3, made, issued, captured):
            machine.fail(f"grep -qF {shlex.quote(v)} ${record}")
            machine.fail(f"grep -qF {shlex.quote(v)} /tmp/dump.sql")
            machine.fail(f"grep -qF {shlex.quote(v)} /tmp/journal")
            machine.fail(f"grep -rqF {shlex.quote(v)} ${hlib.stateDir "alice"} /home/alice /var/log/nginx /var/cache/nginx /var/lib/fake-llm /tmp")
        # the transcript holds the turns (so the search above searched something)
        machine.succeed("sqlite3 -readonly 'file:${home}/state.db?mode=ro' \"select count(*) from messages where content like '%DONE-HTTP%'\" | grep -qv '^0$'")
  '';
}
