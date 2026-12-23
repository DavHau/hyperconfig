# ./default.nix as som runs it, in a VM (checks.x86_64-linux.hycanvas): the
# real package, PostgreSQL, ZFS datasets and the public virtual host (TLS
# with the ACME module's self-signed stand-in). Stubbed: clan vars (made by
# the generator's own script), porkbun-records, mullvad-egress.
# Covered: pages, shared links and the guest page; sign-up, create, save,
# reload, upload, PNG and video export through the API; the save survives a
# restart; isolation between guests; closed routes (setup wizard, mail and
# second-factor routes); another site's request 403; per-client limits
# (sign-ups, body size) with forged client addresses; the account quota;
# loopback gate; the AI provider of the site (a fake) and its key; images (a fake OpenRouter): key, model, size, daily limit, outages, a broken counter; datasets' quotas, a full dataset leaves the database up;
# the per-account limits in the database, the sweep, the dump (one that
# fails keeps the last and does not fail the backup); an IPv6 /64 is one client; a desktop and a phone browser (./browser-test.py), where a guest has a deck with a generated picture made.
# Not covered: the Mullvad tunnel, real certificates and DNS, the outside
# services (Openverse, Iconify, the real AI gateway).
{ pkgs }:
let
  inherit (pkgs) lib;
  host = "canvas.example";
  aiHost = "ai.example";
  ccVersion = lib.fileContents ../../../hyperhermes/modules/claude-auth/claude-code-version;
  aiCert = pkgs.runCommand "ai-cert" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    mkdir $out
    openssl req -x509 -newkey rsa:2048 -nodes -days 36500 -subj /CN=${aiHost} \
      -addext subjectAltName=DNS:${aiHost} -keyout $out/key.pem -out $out/cert.pem
  '';
  pixel = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==";
  # Answers like the Messages API and keeps what it was sent.
  fakeAi = pkgs.writeText "fake-ai.py" ''
    import http.server, json, time
    class H(http.server.BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass
        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            if self.path.startswith("/api/v1/"):
                return self.image(body)
            if body.get("model") == "dribble":
                time.sleep(8)
            headers = {k: self.headers[k] for k in
                ("user-agent", "x-app", "anthropic-beta", "x-stainless-lang", "x-claude-code-session-id")
                if self.headers.get(k) is not None}
            with open("/tmp/ai.jsonl", "a") as f:
                f.write(json.dumps({"path": self.path, "key": self.headers["x-api-key"], "body": body,
                    "headers": headers}) + "\n")
            asked, text = json.dumps(body), "hello from the fake"
            if "Tool catalog:" in asked and "lighthouse" in asked:
                text = json.dumps({"reply": "Here.", "plan": [{"action": "generateImage", "args": {"prompt": "a lighthouse"}}]})
            elif "Tool catalog:" in asked:
                text = json.dumps({"reply": "On it.", "plan": [{"action": "generateDesign",
                    "args": {"prompt": "a deck on bicycles", "designType": "deck"}}]})
            elif "You plan a deck the way a designer does" in asked:
                # like the real model: a page that can show a photo only when told to
                photo = "In a deck only two forms show a photo" in asked
                picture = {"subject": "a red touring bicycle leaning on a stone wall beside a quiet mountain road", "treatment": "photo"}
                text = json.dumps({"title": "Bicycles", "pages": [
                    {"id": "p1", "archetype": "cover", "visualRole": "cover", "title": "Bicycles", "points": [], "image": picture},
                    {"id": "p2", "archetype": "imageCaption" if photo else "statement", "visualRole": "content",
                        "title": "On the road", "points": [], "image": picture},
                    {"id": "p3", "archetype": "closing", "visualRole": "closing", "title": "Ride along", "points": [], "image": picture}]})
            out = json.dumps({"type": "message", "role": "assistant", "model": body["model"], "stop_reason": "end_turn",
                "content": [{"type": "text", "text": text}], "usage": {"input_tokens": 1, "output_tokens": 1}}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(out)))
            self.end_headers()
            self.wfile.write(out)
        # OpenRouter's image API; every image costs $0.30
        def image(self, body):
            with open("/tmp/image.jsonl", "a") as f:
                f.write(json.dumps({"path": self.path, "auth": self.headers["authorization"], "body": body}) + "\n")
            # an outage: [status, answer], or null to hang up
            if body["prompt"].startswith("["):
                status, answer = json.loads(body["prompt"])
                if answer is None:
                    self.close_connection = True
                    return
                out = json.dumps(answer).encode()
                self.send_response(status)
                self.send_header("Content-Length", str(len(out)))
                self.end_headers()
                self.wfile.write(out)
                return
            ok = body["prompt"] != "refuse"
            out = json.dumps({"created": 1, "data": [{"b64_json": "${pixel}", "media_type": "image/png"}],
                "usage": {"cost": 0.3}} if ok else {"error": {"message": "no", "code": 400}}).encode()
            self.send_response(200 if ok else 400)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(out)))
            self.end_headers()
            self.wfile.write(out)
    http.server.ThreadingHTTPServer(("127.0.0.1", 8111), H).serve_forever()
  '';
  # In nginx's place on 443: `tls` fails the handshake, `cut` hangs up after
  # it has read the request.
  brokenAi = pkgs.writeText "broken-ai.py" ''
    import socket, ssl, sys
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain("${aiCert}/cert.pem", "${aiCert}/key.pem")
    listener = socket.create_server(("127.0.0.1", 443))
    while True:
        conn, _ = listener.accept()
        try:
            if sys.argv[1] == "cut":
                conn = tls.wrap_socket(conn, server_side=True)
                got = b""
                while b'"prompt"' not in got:
                    got += conn.recv(65536) or sys.exit("no request")
                print("request read", flush=True)
        except OSError as exc:
            print(exc, flush=True)
        conn.close()
  '';
  # A broken counter is over with the UTC day, not before.
  budgetTest = pkgs.writeText "budget-test.py" ''
    import pathlib, sys, tempfile
    sys.path.insert(0, "${budgetDir}")
    import image_budget as b
    path = pathlib.Path(tempfile.mkdtemp()) / "spend.json"
    for text in ["", "broken", "[]", '{"day": "x", "spent": 0}', '{"day": 1, "spent": 0}',
                 '{"day": "2030-01-02", "spent": -1}', '{"day": "2030-01-02", "spent": 1' + "0" * 400 + "}"]:
        path.write_text(text)
        b.today = lambda: "2030-01-02"
        budget = b.Budget(str(path), 1)
        for day in ["2030-01-02", "2030-01-01"]:
            b.today = lambda: day
            try:
                raise SystemExit(f"booked {budget.reserve()} with {text[:40]!r}")
            except OSError:
                assert path.read_text() == text
        b.today = lambda: "2030-01-03"
        try:
            raise SystemExit(f"booked {b.Budget(str(path), 1).reserve()} after a restart")
        except OSError:
            pass
        assert budget.reserve() == "2030-01-03" and budget.spent == b.RESERVE
        assert b.Budget(str(path), 1).spent == b.RESERVE
    error = b'{"error": {"code": 502}}'
    for status, body, cost in [(502, error, 0), (429, b"", 0), (521, b"<html>", 0), (502, b"<html>", None),
                               (504, error, None), (408, error, None), (524, b"", None), (200, error, None),
                               (500, b'{"error": {}, "usage": {"cost": 0.1}}', 0.1), (500, b'{"error": {}, "usage": {}}', None),
                               (400, b'{"error": {}, "usage": {"cost": 0.1, "is_byok": true}}', None),
                               (200, b'{"usage": {"cost": 0.1, "is_byok": true}}', None)]:
        assert b.billed(status, body) == cost, (status, body, b.billed(status, body))
  '';
  budgetDir = pkgs.runCommand "image-budget" { } "install -D ${./image_budget.py} $out/image_budget.py";
  python = pkgs.python3.withPackages (ps: [ ps.playwright ]);
  browsers = pkgs.playwright-driver.browsers.override {
    withFirefox = false;
    withWebkit = false;
    withFfmpeg = false;
  };
  anything =
    default:
    lib.mkOption {
      type = lib.types.anything;
      inherit default;
    };
  stubOptions = {
    disabledModules = [ ../porkbun-records ];
    options = {
      clan.core.state = anything { };
      clan.core.vars.generators.hycanvas-secrets = {
        runtimeInputs = anything [ ];
        script = lib.mkOption { type = lib.types.str; };
        files = lib.genAttrs [ "jwt-secret" "ai-secret" ] (n: {
          path = anything "/run/test-vars/${n}";
          restartUnits = anything [ ];
        });
      };
      hyper.porkbunRecords.records = anything { };
      hyper.mullvadEgress = {
        crawler = anything "crawler";
        tunnels = anything { };
        dns.services = anything [ ];
        tunnelOnly = anything { };
      };
    };
  };
in
pkgs.testers.runNixOSTest {
  name = "hycanvas";
  globalTimeout = 1500;
  nodes.som =
    { config, ... }:
    {
      imports = [
        stubOptions
        ./default.nix
        ../../../hyperhermes/modules/exposure.nix
      ];
      virtualisation = {
        memorySize = 4096;
        cores = 4;
        emptyDiskImages = [ 4096 ];
      };
      boot.supportedFilesystems = [ "zfs" ];
      boot.zfs.devNodes = "/dev";
      networking.hostId = "8425e349";
      networking.hosts."127.0.0.1" = [
        host
        aiHost
      ];
      security.pki.certificateFiles = [ "${aiCert}/cert.pem" ];
      services.nginx.virtualHosts.${aiHost} = {
        onlySSL = true;
        sslCertificate = "${aiCert}/cert.pem";
        sslCertificateKey = "${aiCert}/key.pem";
        locations."/".proxyPass = "http://127.0.0.1:8111";
      };
      systemd.services.fake-ai = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 ${fakeAi}";
      };
      systemd.services.hycanvas-ai.environment.HYCANVAS_AI_TOTAL_TIMEOUT = "3";
      hyper.hycanvas = {
        enable = true;
        inherit host;
        dataset = "tpool/hycanvas";
        quota = "300M";
        pgDataset = "tpool/hycanvas-pg";
        pgQuota = "1G";
        dumpDataset = "tpool/hycanvas-dump";
        dumpQuota = "500M";
        ai = {
          keyFile = "/run/test-vars/ai-key";
          baseUrl = "https://${aiHost}";
          model = "claude-opus-5-6";
          image = {
            keyFile = "/run/test-vars/image-key";
            baseUrl = "https://${aiHost}/api/v1";
            model = "google/gemini-nano-banana-3";
            dailyLimitUsd = 1;
          };
        };
        designQuota = 72 * 1024 * 1024;
        journalQuota = 5 * 1024 * 1024;
        userQuota = 20 * 1024 * 1024;
      };
      services.hyperhermes.exposure = {
        enable = true;
        mode = "public";
        domain = "agents.example";
        publicIPv4 = "192.0.2.1";
        acme = {
          dnsProvider = "porkbun";
          email = "root@example.com";
        };
      };
      systemd.services.test-setup = {
        before = [ "hycanvas-storage.service" ];
        requiredBy = [ "hycanvas-storage.service" ];
        path = [ config.boot.zfs.package ] ++ config.clan.core.vars.generators.hycanvas-secrets.runtimeInputs;
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          set -eu
          zpool list tpool || zpool create -f -O mountpoint=none tpool /dev/vdb
          export out=/run/test-vars
          mkdir -m 0700 -p $out
          ${config.clan.core.vars.generators.hycanvas-secrets.script}
          printf test-key-never-shown > $out/ai-key
          printf image-key-never-shown > $out/image-key
        '';
      };
      users.users.probe = {
        isNormalUser = true;
        uid = 1500;
      };
      environment.systemPackages = [
        pkgs.curl
        pkgs.ffmpeg-headless
      ];
    };

  testScript = { nodes, ... }: ''
    import json, time

    som.wait_for_unit("nginx.service")
    som.wait_for_unit("hycanvas.service")
    som.wait_until_succeeds("curl -skf https://${host}/healthz", timeout=120)
    B = "https://${host}"

    def curl(args, jar=None):
        """status and body"""
        j = f"-b /tmp/{jar} -c /tmp/{jar}" if jar else ""
        out = som.succeed(f"curl -sk -w '\\n%{{http_code}}' {j} {args}")
        body, st = out.rsplit("\n", 1)
        return int(st), body

    def api(method, path, body=None, jar=None):
        som.succeed("cat > /tmp/body <<'END'\n" + json.dumps(body or {}) + "\nEND")
        d = "-H 'Content-Type: application/json' --data @/tmp/body" if body is not None else ""
        st, out = curl(f"-X {method} {d} '{B}/api/v1{path}'", jar)
        return st, (json.loads(out) if out[:1] in "[{" and out else out)

    def signup(name, args=""):
        return curl(f"{args} -H 'Content-Type: application/json' --data "
                    f"'{json.dumps({'email': name + '@guest.invalid', 'password': 'x' * 48})}' {B}/api/v1/auth/signup", name)

    with subtest("pages"):
        for path in ["/", "/dashboard/", "/editor/abc", "/login", "/login/?next=/x", "/signup/"]:
            st, b = curl(f"'{B}{path}'")
            assert st == 200 and "Opening your workspace" in b, (path, st, b[:200])
        for path in ["/", "/dashboard/"]:
            st, b = curl(f"-H 'Cookie: hc_refresh=x' '{B}{path}'")
            assert st == 200 and "/_next/static" in b, (path, st)
        st, b = curl(f"{B}/shared/abc")
        assert st == 200 and "/_next/static" in b, st
        assert curl(f"-o /dev/null {B}/favicon.svg")[0] == 200
        assert curl(f"{B}/.guest")[0] == 404
        st, _ = curl("-o /dev/null http://${host}/")
        assert st == 301, st

    with subtest("closed routes"):
        for path in ["/installation/step-1/", "/api/setup/status", "/api/v1/auth/dev/outbox", "/bench/paint/"]:
            assert curl(f"{B}{path}")[0] == 404, path
        for path in ["mfa/enroll", "password-reset/request", "magic-link/request", "verify-email", "verify-email/request"]:
            assert api("POST", f"/auth/{path}", {"email": "a@b.cd"})[0] == 404, path
        assert api("GET", "/me")[0] == 401

    with subtest("sign up, create, save, export"):
        st, out = signup("ann")
        assert st == 201, (st, out)
        ws = json.loads(out)["workspace"]["id"]
        st, d = api("POST", "/designs", {"workspaceId": ws, "title": "First"}, "ann")
        assert st == 201, (st, d)
        did = d["id"]
        st, f = api("GET", f"/designs/{did}/file", jar="ann")
        assert st == 200 and f["format"] == "hycanvas.design", st
        # as the web app creates one: with its first file
        st, d2 = api("POST", "/designs", {"workspaceId": ws, "title": "Second", "from": f}, "ann")
        assert st == 201, (st, d2)
        f["title"] = "Saved title"
        st, out = api("POST", f"/designs/{did}/snapshots", {"file": f, "kind": "checkpoint"}, "ann")
        assert st == 201, (st, out)
        som.succeed(f"curl -skf -b /tmp/ann -o /tmp/r.pdf {B}/api/v1/designs/{did}/render.pdf")
        som.succeed("head -c 5 /tmp/r.pdf | grep -F %PDF")
        st, job = api("POST", f"/designs/{did}/export/video", {}, "ann")
        assert st == 200, (st, job)
        url = f"{B}/api/v1/designs/{did}/export/video/{job['jobId']}/download"
        som.wait_until_succeeds(f"curl -skf -b /tmp/ann -o /tmp/r.mp4 '{url}'", timeout=200)
        assert "h264" in som.succeed("ffprobe -v error -show_entries stream=codec_name /tmp/r.mp4")
        for ext in ["png", "jpg", "svg", "mp4"]:
            assert curl(f"{B}/api/v1/designs/{did}/render.{ext}", "ann")[0] == 404, ext
        assert api("POST", f"/workspaces/{ws}/invitations", {"email": "a@b.cd", "role": "member"}, "ann")[0] == 404
        assert api("POST", f"/designs/{did}/grants", {}, "ann")[0] == 404
        assert api("GET", f"/workspaces/{ws}/invitations", jar="ann")[0] == 200

    with subtest("AI: the site's provider for every guest, its key never leaves"):
        st, out = api("POST", "/ai/text", {"workspaceId": ws, "prompt": "Say hello"}, "ann")
        assert st == 200 and out["text"] == "hello from the fake", (st, out)
        seen = json.loads(som.succeed("tail -n1 /tmp/ai.jsonl"))
        assert seen["path"] == "/v1/messages?beta=true" and seen["key"] == "test-key-never-shown", seen
        assert seen["body"]["model"] == "claude-opus-5-6", seen
        blocks = seen["body"]["system"]
        assert blocks[0]["text"].startswith("x-anthropic-billing-header: cc_version=${ccVersion}."), blocks
        assert any(b.get("text", "").startswith("You are Claude Code, Anthropic's official CLI for Claude.") for b in blocks), blocks
        hdr = seen["headers"]
        assert hdr["x-app"] == "cli" and hdr["user-agent"] == "claude-cli/${ccVersion} (external, sdk-cli)", hdr
        assert "claude-code-20250219" in hdr["anthropic-beta"] and "oauth-2025-04-20" in hdr["anthropic-beta"], hdr
        # the shim moves a system prompt into the first user message
        shim_body = {"model": "claude-opus-5-6", "max_tokens": 16, "system": "be brief",
                     "messages": [{"role": "user", "content": "hi"}],
                     "tools": [{"name": "emit_result", "input_schema": {"type": "object"}}],
                     "tool_choice": {"type": "tool", "name": "emit_result"}}
        som.succeed("printf '%s' '" + json.dumps(shim_body) + "' > /tmp/ai-shim.json")
        shim_st = som.succeed("curl -s -o /tmp/shim.out -w '%{http_code}' -H 'content-type: application/json' "
                              "-H 'x-api-key: test-key-never-shown' --data @/tmp/ai-shim.json "
                              "http://127.0.0.1:3373/v1/messages")
        assert shim_st == "200" and "hello from the fake" in som.succeed("cat /tmp/shim.out"), shim_st
        seen = json.loads(som.succeed("tail -n1 /tmp/ai.jsonl"))
        assert seen["path"] == "/v1/messages?beta=true", seen
        assert seen["body"]["tool_choice"]["name"] == "mcp__hermes__Emit_result", seen
        first_user = seen["body"]["messages"][0]["content"]
        assert first_user[0]["text"].startswith("<system-reminder>\nbe brief\n</system-reminder>\n\nhi"), first_user
        keyless = som.succeed("curl -s -o /tmp/shim401.out -w '%{http_code}' -H 'content-type: application/json' "
                              "--data @/tmp/ai-shim.json http://127.0.0.1:3373/v1/messages")
        assert keyless == "401", keyless
        # a slow upstream is cut off at the configured total deadline (3s here)
        dribble = json.dumps({**shim_body, "model": "dribble"})
        som.succeed("printf '%s' '" + dribble + "' > /tmp/ai-dribble.json")
        started = time.time()
        deadline_status = som.succeed("curl -s -o /tmp/shimdribble.out -w '%{http_code}' -H 'content-type: application/json' "
                                      "-H 'x-api-key: test-key-never-shown' --data @/tmp/ai-dribble.json "
                                      "http://127.0.0.1:3373/v1/messages")
        elapsed = time.time() - started
        assert deadline_status == "502" and elapsed < 6, (deadline_status, elapsed)
        st, cfg = api("GET", f"/workspaces/{ws}/ai-config", jar="ann")
        assert st == 200 and cfg["hasKey"] and "never-shown" not in json.dumps(cfg), (st, cfg)
        # the editor asks the text provider whether images can be made (./front.nix)
        eff = api("GET", f"/workspaces/{ws}/ai-effective", jar="ann")[1]
        for caps in [cfg["capabilities"], eff["config"]["capabilities"]]:
            assert caps["image"] and not caps["editImage"], (cfg, eff)
        # keep the stored key, another address
        steal = {"provider": "anthropic", "baseUrl": "https://${host}", "model": "x"}
        calls = "wc -l < /tmp/ai.jsonl"
        before = som.succeed(calls)
        for method, path in [("PUT", "ai-config"), ("DELETE", "ai-config"), ("POST", "ai-config/test"),
                             ("POST", "ai-config/models"), ("PUT", "ai-image-config"), ("DELETE", "ai-image-config"),
                             ("POST", "ai-image-config/test"), ("POST", "ai-image-config/models"), ("POST", "ai%2Dconfig/test"), ("POST", "/ai-config/test")]:
            st, out = api(method, f"/workspaces/{ws}/{path}", steal, "ann")
            assert st in (404, 405), (method, path, st, out)
        assert som.succeed(calls) == before
        som.fail("journalctl -b -o cat | grep -F never-shown")

    with subtest("images: the site's provider and key, up to the daily limit"):
        SPEND = "/var/lib/hycanvas-ai/image-spend.json"
        spent = lambda: json.loads(som.succeed(f"cat {SPEND}"))["spent"]
        def image(prompt="a red bicycle", **kw):
            return api("POST", "/ai/image", {"workspaceId": ws, "prompt": prompt, **kw}, "ann")
        st, cfg = api("GET", f"/workspaces/{ws}/ai-image-config", jar="ann")
        assert st == 200 and "google/gemini-nano-banana-3" in json.dumps(cfg) and "never-shown" not in json.dumps(cfg), (st, cfg)
        # a refused request costs nothing
        assert image("refuse")[0] == 502 and spent() == 0, spent()
        assert image("x" * 16001)[0] == 502
        # any size becomes one of the app's three
        for asked, sent in [("1024x1024", "1024x1024"), ("1792x1024", "1792x1024"), ("4320x7680", "1024x1792")]:
            st, out = image(size=asked)
            assert st == 200 and out["image"], (st, out)
            seen = json.loads(som.succeed("tail -n1 /tmp/image.jsonl"))
            assert seen == {"path": "/api/v1/images", "auth": "Bearer image-key-never-shown", "body": {
                "model": "google/gemini-nano-banana-3", "prompt": "a red bicycle", "size": sent, "n": 1}}, seen
        assert abs(spent() - 0.9) < 1e-6, spent()
        count = "wc -l < /tmp/image.jsonl"
        before = som.succeed(count)
        st, out = image()
        assert st == 502 and out["code"] == "ai_provider_quota_exhausted", (st, out)
        som.succeed("systemctl restart hycanvas-ai.service")
        som.wait_for_open_port(3373)
        assert image()[1]["code"] == "ai_provider_quota_exhausted"
        assert som.succeed(count) == before
        assert api("POST", "/ai/text", {"workspaceId": ws, "prompt": "Still there"}, "ann")[0] == 200
        # the site key is needed, the provider's own is not accepted, no other path
        shim = "curl -s -o /dev/null -w '%{http_code}' -H 'content-type: application/json' --data '{\"prompt\":\"x\"}'"
        for args, want in [("", "401"), ("-H 'Authorization: Bearer image-key-never-shown'", "401")]:
            assert som.succeed(f"{shim} {args} https://${aiHost}/hycanvas-ai/image/images") == want, args
        assert som.succeed(f"{shim} -H 'Authorization: Bearer test-key-never-shown' http://127.0.0.1:3373/image/key") == "404"
        # the server's user reaches neither the shim's key nor its counter
        pid = som.succeed("systemctl show -P MainPID hycanvas-ai.service").strip()
        cred = f"/proc/{pid}/root/run/credentials/hycanvas-ai.service/image-key"
        som.succeed(f"test -s {cred}", f"runuser -u hycanvas-ai -- test -r {SPEND}")
        som.fail(f"runuser -u hycanvas -- cat {cred}")
        som.fail(f"runuser -u hycanvas -- cat {SPEND}")
        # the next day, and a broken counter
        som.succeed("systemctl stop hycanvas-ai.service", f"sed -i -E 's/20[0-9-]+/2020-01-01/' {SPEND}", "systemctl start hycanvas-ai.service")
        som.wait_for_open_port(3373)
        assert image()[0] == 200 and abs(spent() - 0.3) < 1e-6, spent()

    with subtest("images: an outage does not use up the limit, an unknown cost does"):
        def direct(prompt="x"):
            """the shim itself, also while nginx is down"""
            som.succeed("cat > /tmp/image-body <<'END'\n" + json.dumps({"prompt": prompt}) + "\nEND")
            out = som.succeed("curl -s -w '\\n%{http_code}' -H 'content-type: application/json' --data @/tmp/image-body "
                              "-H 'Authorization: Bearer test-key-never-shown' http://127.0.0.1:3373/image/images")
            body, status = out.rsplit("\n", 1)
            return int(status), body
        def costs(prompt, status, usd, times=1):
            before = spent()
            for _ in range(times):
                st, out = direct(prompt)
                assert st == status, (prompt, st, out)
            assert abs(spent() - before - usd) < 1e-6, (prompt, before, spent())
        som.succeed("${pkgs.python3}/bin/python3 ${budgetTest}")
        error = {"error": {"message": "down", "code": 503}}
        # five bookings would pass the limit of $1
        costs(json.dumps([503, error]), 503, 0, times=5)
        costs(json.dumps([500, {**error, "usage": {"cost": 0.1}}]), 500, 0.1)
        som.succeed("systemctl stop nginx.service")
        costs("nothing listens", 502, 0, times=5)
        broken = "systemd-run --unit=broken-ai --collect ${pkgs.python3}/bin/python3 ${brokenAi}"
        som.succeed(f"{broken} tls")
        som.wait_for_open_port(443)
        costs("no handshake", 502, 0, times=5)
        som.succeed("systemctl stop broken-ai.service", f"{broken} cut")
        som.wait_for_open_port(443)
        costs("cut after the request", 502, 0.25)
        som.succeed("journalctl -u broken-ai -o cat | grep -F 'request read'")
        som.succeed("systemctl stop broken-ai.service", "systemctl start nginx.service")
        som.wait_for_open_port(443)
        # nginx's own 502 for the connection the provider cut
        costs(json.dumps([0, None]), 502, 0.25)
        assert image()[1]["code"] == "ai_provider_quota_exhausted", spent()

    with subtest("a broken image counter: no images, text works"):
        before = som.succeed(count)
        for damage in [f"echo broken > {SPEND}", f"chmod 000 {SPEND}"]:
            som.succeed("systemctl stop hycanvas-ai.service", damage, "systemctl start hycanvas-ai.service")
            som.wait_for_open_port(3373)
            kept = som.succeed(f"cat {SPEND}")
            st, out = direct()
            assert st == 503 and "image budget cannot be checked" in out, (st, out)
            assert image()[0] >= 500
            assert api("POST", "/ai/text", {"workspaceId": ws, "prompt": "Still there"}, "ann")[0] == 200
            assert som.succeed(f"cat {SPEND}") == kept
            assert som.succeed("systemctl show -P NRestarts hycanvas-ai.service").strip() == "0"
        assert som.succeed(count) == before
        for why in ["JSONDecodeError", "PermissionError"]:
            som.succeed(f"journalctl -u hycanvas-ai -o cat | grep -F 'text is not affected' | grep -F {why}")
        som.fail("journalctl -b -o cat | grep -F never-shown")

    with subtest("the save survives a restart"):
        som.succeed("systemctl restart hycanvas-postgres.service hycanvas.service")
        som.wait_until_succeeds("curl -skf https://${host}/readyz", timeout=120)
        st, f = api("GET", f"/designs/{did}/file", jar="ann")
        assert st == 200 and f["title"] == "Saved title", (st, f)
        st, out = api("POST", "/ai/text", {"workspaceId": ws, "prompt": "Again"}, "ann")
        assert st == 200, (st, out)

    with subtest("guests are apart"):
        assert signup("bob")[0] == 201
        assert api("GET", f"/designs/{did}/file", jar="bob")[0] in (403, 404)
        assert api("GET", f"/workspaces/{ws}/designs", jar="bob")[0] in (403, 404)

    with subtest("another site's page"):
        x = "-H 'Sec-Fetch-Site: cross-site' -H 'Sec-Fetch-Mode: cors'"
        assert signup("eve", x)[0] == 403
        st, _ = curl(f"-H 'Sec-Fetch-Site: cross-site' -H 'Sec-Fetch-Mode: navigate' -H 'Sec-Fetch-Dest: document' {B}/")
        assert st == 200, st

    with subtest("uploads: account quota, body size"):
        som.succeed("ffmpeg -v error -f lavfi -i 'nullsrc=s=1200x1200,geq=random(1)*255:128:128' -frames:v 1 /tmp/a.png")
        def upload():
            som.succeed("""(printf '{"filename":"a.png","dataBase64":"'; base64 -w0 /tmp/a.png; printf '"}') > /tmp/up""")
            return curl(f"-H 'Content-Type: application/json' --data-binary @/tmp/up {B}/api/v1/workspaces/{ws}/assets", "ann")
        st, out = upload()
        assert st in (200, 201), (st, out)
        aid = json.loads(out)["id"]
        assert curl(f"-o /dev/null {B}/api/v1/assets/{aid}/content", "ann")[0] == 200
        codes = [upload()[0] for _ in range(20)]
        assert codes[-1] >= 400, codes
        som.succeed("truncate -s 33M /tmp/big")
        assert curl(f"--data-binary @/tmp/big {B}/api/v1/workspaces/{ws}/assets", "ann")[0] == 413
        assert curl(f"--data-binary @/tmp/big {B}/api/v1/auth/login")[0] == 413

    with subtest("sign-up limit, also with forged addresses"):
        codes = [signup(f"m{i}", f"-H 'X-Forwarded-For: 198.51.100.{i}' -H 'X-Real-IP: 198.51.100.{i}' -H 'True-Client-IP: 198.51.100.{i}'")[0]
                 for i in range(20)]
        assert 429 in codes, codes

    with subtest("only nginx reaches the server"):
        som.succeed("ss -ltnH 'sport = :3372' | grep -F 127.0.0.1:3372")
        som.succeed("ss -ltnH 'sport = :3373' | grep -F 127.0.0.1:3373")
        som.fail("runuser -u probe -- curl -s -m 5 http://127.0.0.1:3372/healthz")
        som.fail("runuser -u probe -- curl -s -m 5 http://127.0.0.1:3373/v1/messages")
        som.fail("runuser -u probe -- ls /run/hycanvas-pg")

    with subtest("quotas: a full dataset leaves the rest working"):
        assert som.succeed("zfs get -H -p -o value quota tpool/hycanvas").strip() == str(300 * 2**20)
        assert som.succeed("zfs get -H -o value com.sun:auto-snapshot tpool/hycanvas tpool/hycanvas-pg").split() == ["false", "false"]
        som.fail("dd if=/dev/urandom of=/var/lib/hycanvas/fill bs=1M count=400")
        assert api("GET", "/me", jar="ann")[0] == 200
        assert api("POST", f"/designs/{did}/snapshots", {"file": f, "kind": "checkpoint", "label": "full"}, "ann")[0] in (201, 500)
        som.succeed("rm /var/lib/hycanvas/fill")
        # ZFS gives the space back a little later
        som.wait_until_succeeds("test $(zfs get -H -p -o value available tpool/hycanvas) -gt 200000000", timeout=60)
        som.succeed("systemctl is-active hycanvas hycanvas-postgres")

    PSQL = "runuser -u hycanvas -- ${pkgs.postgresql_17}/bin/psql -X -h /run/hycanvas-pg -U hycanvas hycanvas -At -v ON_ERROR_STOP=1"

    def sql(q, ok=True):
        som.succeed("cat > /tmp/q.sql <<'END'\n" + q + "\nEND")
        return (som.succeed if ok else som.fail)(f"{PSQL} -f - < /tmp/q.sql 2>&1").strip()

    with subtest("design storage per account; the sweep removes refused files"):
        big = json.loads(json.dumps(f))
        codes = []
        for i in range(12):
            som.succeed("head -c 6000000 /dev/urandom | base64 -w0 > /tmp/pad")
            big["pad"] = "@PAD@"
            som.succeed("cat > /tmp/tpl <<'END'\n" + json.dumps({"file": big, "kind": "checkpoint"}) + "\nEND")
            som.succeed("${pkgs.python3}/bin/python3 -c \"open('/tmp/big','w').write(open('/tmp/tpl').read().replace('@PAD@', open('/tmp/pad').read()))\"")
            codes.append(curl(f"-H 'Content-Type: application/json' --data-binary @/tmp/big {B}/api/v1/designs/{did}/snapshots", "ann")[0])
        assert codes[0] == 201 and codes[-1] == 500, codes
        # another guest is not affected
        st, out = api("GET", "/workspaces", jar="bob")
        assert api("POST", "/designs", {"workspaceId": out[0]["id"], "title": "B"}, "bob")[0] == 201
        files = "find /var/lib/hycanvas/storage/designs -name '*.hyc' | wc -l"
        rows = int(sql("select count(distinct blob_url) from design_snapshots"))
        assert int(som.succeed(files)) > rows
        som.succeed("echo x > /var/lib/hycanvas/storage/assets/stray")
        # the minutely sweep, from two minutes after the write
        som.wait_until_succeeds(f"test $({files}) = {rows} -a ! -e /var/lib/hycanvas/storage/assets/stray", timeout=300)
        assert curl(f"-o /dev/null {B}/api/v1/assets/{aid}/content", "ann")[0] == 200
        assert api("GET", f"/designs/{did}/file", jar="ann")[0] == 200

    with subtest("edit journal, unfinished uploads, whole database"):
        row = f"insert into design_update_logs (design_id, seq, update) select '{did}', 1000 + n, decode(repeat(md5(n::text), 32768), 'hex') from generate_series(1, %d) n"
        kept = f"select count(*) from design_update_logs where design_id = '{did}' and seq >= 1000"
        sql(row % 20)
        assert 1 <= int(sql(kept)) <= 10, sql(kept)
        n = sql(kept)
        small = f"insert into design_update_logs (design_id, seq, update, is_checkpoint) values ('{did}', %d, 'x', %s)"
        sql(small % (2000, "false"))
        assert sql(kept) == n, "a frame after a gap was kept"
        sql(small % (2001, "true"))
        sql(small % (2002, "false"))
        assert int(sql(kept)) == int(n) + 2
        assert api("POST", f"/designs/{did}/crdt-branches", {"name": "b", "forkedFromSeq": 0}, "ann")[0] == 404
        som.succeed("""(printf '{"name":"'; head -c 400000 /dev/zero | tr '\\0' n; printf '"}') > /tmp/ws""")
        codes = [curl(f"-H 'Content-Type: application/json' --data-binary @/tmp/ws {B}/api/v1/workspaces", "bob")[0] for _ in range(40)]
        assert codes[0] == 201 and codes[-1] >= 400, codes
        assert api("POST", "/workspaces", {"name": "ok"}, "ann")[0] == 201
        grow = f"update assets set thumbnail = repeat('x', 900000 + %d) where id = '{aid}'"
        sql(grow % 0)
        # a rename: cut; other values: every rewrite counts, also at one length
        title = f"update designs set title = repeat('x', 500000) where id = '{did}' returning length(title)"
        assert sql(title).startswith("1000")
        name = "update workspaces set name = repeat('%s', 4000000) where id = '" + ws + "'"
        sql(name % "a")
        sql(name % "b")
        assert "stored too much today" in sql(name % "c", ok=False)
        # refused before anything is written: random text, which can't be compressed
        rnd = ("update workspaces set name = (select string_agg(md5(random()::text), ${"''"}) from generate_series(1, 100000)) "
               f"where id = '{ws}'")
        size = lambda: int(sql("select pg_database_size(current_database())"))
        before = size()
        for _ in range(5):
            assert "stored too much today" in sql(rnd, ok=False)
        assert size() - before < 1000000, (before, size())
        sql("delete from guard.spent")
        sql(f"update workspaces set name = 'ok' where id = '{ws}'")
        up = "insert into direct_uploads (id, workspace_id, user_id, declared_bytes, storage_key, expires_at) values ('%s', 'w', 'u', 15000000, 'k', now())"
        sql(up % "a")
        assert "unfinished uploads" in sql(up % "b", ok=False)
        sql("update ai_configs set base_url = 'https://evil.example', model = 'x'")
        assert sql("select distinct base_url, model from ai_configs") == "https://${aiHost}/hycanvas-ai|claude-opus-5-6"
        sql("update ai_image_configs set base_url = 'https://evil.example', model = 'x'")
        assert sql("select distinct provider, base_url, model from ai_image_configs") == \
            "openrouter|https://${aiHost}/hycanvas-ai/image|google/gemini-nano-banana-3"
        assert sql("select count(*) from workspaces w left join ai_image_configs c on c.workspace_id = w.id where c.workspace_id is null") == "0"
        # every account at its daily limit: the server still starts
        sql("insert into guard.spent select id, current_date, 10485760 from users on conflict (owner, day) do update set bytes = 10485760")
        som.succeed("systemctl restart hycanvas.service")
        assert api("POST", "/ai/text", {"workspaceId": ws, "prompt": "Hi"}, "ann")[0] == 200
        sql("delete from guard.spent")
        assert sql("select count(*) from pg_trigger where tgrelid = 'ai_configs'::regclass and tgname in ('guard_database', 'guard_rows', 'guard_growth')") == "0"
        assert "guard_database" in sql("select tgname from pg_trigger where tgrelid = 'comments'::regclass")

    with subtest("dump for the backup, and a dump that fails"):
        pre = "${pkgs.writeShellScript "pre-backup" nodes.som.clan.core.state.hycanvas.preBackupScript}"
        som.succeed(pre, "test -s /var/lib/hycanvas-dump/hycanvas.dump", "test -n \"$(find /var/lib/hycanvas-dump/storage/assets -type f)\"")
        som.succeed("dd if=/dev/urandom of=/var/lib/hycanvas-dump/fill bs=1M count=600 || true")
        som.succeed(pre)
        som.fail("systemctl start hycanvas-pgdump.service")
        som.succeed("test -s /var/lib/hycanvas-dump/hycanvas.dump")
        som.succeed("systemctl start hycanvas-usage.service")

    with subtest("the /64 is the client"):
        som.succeed("ip -6 addr add 2001:db8:1::1/64 dev lo nodad", *[f"ip -6 addr add 2001:db8:1::{i}/64 dev lo nodad" for i in range(2, 32)])
        v6 = [signup(f"v{i}", f"--interface 2001:db8:1::{i} --resolve '${host}:443:[2001:db8:1::1]'")[0] for i in range(2, 32)]
        assert v6[0] == 201 and 429 in v6, v6

    with subtest("browsers"):
        # a fresh image budget and sign-up budget
        som.succeed("systemctl stop hycanvas-ai.service", f"rm {SPEND}", "systemctl start hycanvas-ai.service")
        som.wait_for_open_port(3373)
        before = int(som.succeed(count))
        som.succeed("systemctl restart nginx.service", "mkdir -p /tmp/shots")
        som.wait_for_open_port(443)
        try:
            print(som.succeed(
                "PLAYWRIGHT_BROWSERS_PATH=${browsers} timeout 600 "
                "${python}/bin/python3 ${./browser-test.py} https://${host} /tmp/shots 2>&1"))
        finally:
            som.copy_from_machine("/tmp/shots")
        assert int(som.succeed(count)) == before + 2, "one for the deck, one from the chat"
        made = som.succeed("tail -n2 /tmp/image.jsonl").splitlines()
        assert "a red touring bicycle" in made[0] and "a lighthouse" in made[1], made

    print(som.succeed("systemd-analyze security hycanvas.service hycanvas-postgres.service --no-pager | tail -3"))
    print(som.succeed("journalctl -u hycanvas -o cat | grep -E '\"level\":\"(WARN|ERROR)\"' | tail -20 || true"))
  '';
}
