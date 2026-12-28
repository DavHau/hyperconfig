# The publish module in local mode, end to end, on one machine: dex (the
# sso module's local issuer) with three accounts, alice owning one agent,
# bob two (bob, and dan, which publishes nothing) and carol none, and echo
# apps standing in for what alice publishes (hermes itself does not run:
# its units are off). Everything is
# reached the way a browser on the host does, at
# http://<port>.<agent>.hermes.localhost:8473/.
#
# Checks:
# - alice signs in on her private port (its own login, dex's form) and
#   gets her app; the login cookie is host-only, so her next port signs in
#   again on its own host; the post-login redirect stays on the host,
# - bob, signed in, gets 403 on alice's port; his session copied to her
#   host does not open it; carol, in no agent's group, is refused by the
#   login itself (dex admits everyone: the proxy's group check),
# - the 403 page's "Sign in with another passkey": bob, signed in, takes
#   the button, signs in as alice and lands on the page he asked for (the
#   issuer redirect asks for prompt=select_account); the page is the same
#   for every account and port; the button's endpoint takes same-origin
#   POSTs only, and the return path stays a path on the host,
# - a public port needs no login; a port under the wrong agent's name is
#   no server,
# - no login cookie reaches an app; apps set cookies on their own host
#   only; Origin and the forwarded headers as the skill promises; the
#   Fetch Metadata gate on private ports,
# - bypassing the proxy: another agent cannot dial alice's ports, the
#   sockets nginx dials, or the login's socket; a squatter on alice's port
#   gets nothing and the visitor gets 502,
# - the rendered skill shows the local URLs and the port table; no ACME
#   certificate and no DNS record in local mode,
# - no sign-in callback's query (private port, dashboard) is in a log: not in
#   the login's own, nor in nginx's error log with the backend down,
# - eve is paused: nginx answers for her dashboard itself, no bridge starts
#   and nothing is logged per request; nginx cannot dial her port either,
# - dan opted out (publish.enable = false): no port sockets, no skill, not
#   in the table.
{ pkgs, self }:
let
  inherit (pkgs) lib;
  domain = "hermes.localhost";
  port = 8473;
  secrets = "/var/lib/publish-secrets";
  python = pkgs.python3.withPackages (ps: [
    ps.bcrypt
    ps.requests
  ]);
  # uid 1001: 33100-33149 private, 33150-33199 public; uid 1002: 33200-.
  alicePrivate = 33100;
  alicePrivate2 = 33101;
  alicePublic = 33150;
  bobPrivate = 33200;
  # uid 1003, opted out: would be 33300-.
  danPrivate = 33300;
  # extraPortWindows below: uid 1001's 30010-30014 private, 30015- public.
  alicePublicExtra = 30015;
  urlOf = p: agent: "http://${toString p}.${agent}.${domain}:${toString port}";
  echoPorts = [
    alicePrivate
    alicePrivate2
    alicePublic
    alicePublicExtra
  ];
in
pkgs.testers.runNixOSTest (
  { containers, ... }:
  let
    nodes = containers;
  in
  {
    name = "hyperhermes-publish";

    # A container test (systemd-nspawn, no VM): nginx, dex and the
    # owner-only sockets need no kernel of their own.
    containers.machine = {
      imports = [
        self.nixosModules.default
        ../container-pam.nix
      ];
      environment.systemPackages = [
        pkgs.curl
        python
      ];

      services.hyperhermes = {
        pythonPackages = _: [ ];
        agents = {
          alice.uid = 1001;
          bob.uid = 1002;
          dan = {
            uid = 1003;
            publish.enable = false;
          };
          eve = {
            uid = 1004;
            publish.enable = false;
            paused = true;
          };
        };
        exposure.enable = true;
        # The dashboards never run here: refuse at once, not after 25 s.
        forwards.dashboard.waitSecs = lib.mkForce 0;
        sso = {
          enable = true;
          accounts = {
            alice = "alice";
            bob = "bob";
            dan = "bob";
            eve = "bob";
          };
          clients = lib.genAttrs [ "hermes-alice" "hermes-bob" "hermes-dan" "hermes-eve" "hermes-serve" ] (id: {
            secretFile = "${secrets}/${id}";
          });
          dex.users = lib.genAttrs [ "alice" "bob" "carol" ] (account: {
            passwordHashFile = "${secrets}/${account}.hash";
          });
        };
        dashboards.enable = true;
        publish = {
          enable = true;
          cookieSecretFile = "${secrets}/serve-cookie";
          extraPortWindows = [
            {
              base = 30000;
              portsPerKind = 5;
            }
          ];
        };
      };
      # The agents' own units are not under test.
      systemd.services = lib.mkMerge [
        (lib.genAttrs (lib.concatMap (agent: [
          "hermes-agent-${agent}"
          "hermes-dashboard-${agent}"
          "hermes-python-venv-${agent}"
        ]) [ "alice" "bob" "dan" "eve" ]) (_: { enable = false; }))

        # alice's apps.
        (lib.listToAttrs (
          map (
            p:
            lib.nameValuePair "echo-${toString p}" {
              wantedBy = [ "multi-user.target" ];
              serviceConfig = {
                User = "alice";
                ExecStart = "${pkgs.python3}/bin/python3 ${./echo.py} ${toString p} /run/echo-${toString p}/log";
                RuntimeDirectory = "echo-${toString p}";
                RuntimeDirectoryMode = "0755";
                RuntimeDirectoryPreserve = true;
              };
            }
          ) echoPorts
        ))

        {
          # Stand-ins for the deployment's secrets, created at runtime.
          publish-secrets = {
            wantedBy = [ "multi-user.target" ];
            requiredBy = [
              "dex.service"
              "oauth2-proxy-serve.service"
            ];
            before = [
              "dex.service"
              "oauth2-proxy-serve.service"
            ];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
            };
            script = ''
              install -d -m 700 ${secrets}
              for id in hermes-alice hermes-bob hermes-dan hermes-eve hermes-serve; do
                echo -n "client-secret-$id" > ${secrets}/$id
              done
              echo -n 0123456789abcdef0123456789abcdef > ${secrets}/serve-cookie
              for user in alice bob carol; do
                ${python}/bin/python3 -c "import bcrypt; print(bcrypt.hashpw(b'$user-password', bcrypt.gensalt(10)).decode())" \
                  > ${secrets}/$user.hash
              done
            '';
          };
          # Discovery needs dex up.
          oauth2-proxy-serve.after = [ "dex.service" ];
        }
      ];
    };

    testScript = ''
      import json
      import urllib.parse

      skill_dirs = ${builtins.toJSON nodes.machine.services.hyperhermes.agents.alice.skillDirs}
      dan_skill_dirs = ${builtins.toJSON nodes.machine.services.hyperhermes.agents.dan.skillDirs}
      certs = ${builtins.toJSON (lib.attrNames nodes.machine.security.acme.certs)}
      dns_records = ${builtins.toJSON nodes.machine.services.hyperhermes.exposure.dnsRecords}

      def curl(url, *opts):
          """(status, body) of one request, not followed."""
          out = machine.succeed(f"curl -s -o /tmp/body -w '%{{http_code}}' {' '.join(opts)} '{url}'")
          return out, machine.succeed("cat /tmp/body")

      def location(url, *opts):
          out = machine.succeed(f"curl -s -o /dev/null -w '%{{http_code}} %{{redirect_url}}' {' '.join(opts)} '{url}'")
          code, _, loc = out.partition(" ")
          return code, loc

      def echo_log(p):
          return [json.loads(l) for l in machine.succeed(f"cat /run/echo-{p}/log").splitlines()]

      def serve(url, account, expect):
          out = machine.succeed(
              f"${python}/bin/python3 ${./serve.py} {url} {account}@${domain} {account}-password {expect}"
          )
          print(out)
          return json.loads(out.strip().splitlines()[-1])

      start_all()
      machine.wait_for_unit("dex.service")
      machine.wait_for_unit("nginx.service")
      for p in (${toString alicePrivate}, ${toString alicePrivate2}, ${toString alicePublic}, ${toString alicePublicExtra}):
          machine.wait_for_unit(f"echo-{p}.service")
          machine.wait_for_open_port(p)
      machine.wait_until_succeeds("curl -sf -o /dev/null --unix-socket /run/oauth2-proxy-serve.sock http://localhost/ping", timeout=120)

      with subtest("alice signs in on her private port and gets her app"):
          alice = serve("${urlOf alicePrivate "alice"}/p?x=1", "alice", "ok")
          session = alice["_hermes_serve"]
          seen = [e for e in echo_log(${toString alicePrivate}) if e["path"] == "/p?x=1"][-1]
          print(seen)
          assert seen["host"] == "127.0.0.1:${toString alicePrivate}", seen
          assert seen["forwarded_host"] == "${toString alicePrivate}.alice.${domain}:${toString port}", seen
          assert seen["forwarded_proto"] == "http", seen
          assert not any("_hermes_serve" in c for c in seen["cookie"]), seen

      with subtest("the login is per host; its redirect stays on the host"):
          # (the browser sends the host-only cookie of the first port nowhere else)
          code, loc = location("${urlOf alicePrivate2 "alice"}/")
          assert code == "302" and loc.startswith("http://localhost:${toString port}/auth?"), (code, loc)
          assert "redirect_uri=http%3A%2F%2F${toString alicePrivate2}.alice.${domain}%3A${toString port}%2F.hermes-serve-login%2Fcallback" in loc, loc
          code, loc = location("${urlOf alicePrivate "alice"}/.hermes-serve-login/start?rd=https://evil.example/")
          assert code == "302" and "evil.example" not in loc, (code, loc)
          # oauth2-proxy-serve: callback from the request's host, no cookie
          # domain, no redirect beyond it, no TCP listener.
          cat = machine.succeed("systemctl cat oauth2-proxy-serve")
          for flag in ("--redirect-url", "--cookie-domain", "--whitelist-domain"):
              assert flag not in cat, (flag, cat)
          listen = machine.succeed("ss -Hltn | awk '{print $4}'").split()
          assert not any(a.endswith((":4180", ":4181", ":4182")) for a in listen), listen

      with subtest("bob gets 403 on alice's port; carol is refused by the login"):
          bob = serve("${urlOf alicePrivate "alice"}/", "bob", "forbidden")
          # bob's session replayed on alice's other port: still bob.
          code, body = curl("${urlOf alicePrivate2 "alice"}/", f"-H 'Cookie: _hermes_serve={bob['_hermes_serve']}'")
          assert code == "403" and "Not published" in body, (code, body)
          # alice's own session, replayed on bob's host: still her account.
          code, body = curl("${urlOf bobPrivate "bob"}/", f"-H 'Cookie: _hermes_serve={session}'")
          assert code == "403" and "Not published" in body, (code, body)
          serve("${urlOf alicePrivate "alice"}/", "carol", "refused")

      with subtest("wrong account: the 403 page's button signs in with another"):
          out = machine.succeed("${python}/bin/python3 ${./relogin.py} '${urlOf alicePrivate "alice"}/deep/page?q=1' bob@${domain} alice@${domain}")
          print(out)
          assert out.strip().endswith("ok"), out

      with subtest("the 403 page tells nothing about the host"):
          # bob on a port with an app, on one without, alice on bob's port:
          # the same page, byte for byte, but for the path in the button.
          pages = [curl(u, f"-H 'Cookie: _hermes_serve={c}'") for u, c in (
              ("${urlOf alicePrivate "alice"}/x", bob["_hermes_serve"]),
              ("${urlOf (alicePrivate + 7) "alice"}/x", bob["_hermes_serve"]),
              ("${urlOf bobPrivate "bob"}/x", session))]
          assert all(code == "403" for code, _ in pages), pages
          assert len({body for _, body in pages}) == 1, pages
          assert "Sign in with another passkey" in pages[0][1] and "alice" not in pages[0][1] and "bob" not in pages[0][1], pages[0]
          hdrs = machine.succeed(f"curl -s -D - -o /dev/null -H 'Cookie: _hermes_serve={bob['_hermes_serve']}' ${urlOf alicePrivate "alice"}/x").lower()
          assert "content-type: text/html" in hdrs and "cache-control: no-store" in hdrs and "frame-ancestors 'none'" in hdrs, hdrs
          # The request path is escaped into the form, never markup.
          code, body = curl("${urlOf alicePrivate "alice"}/%22%3E%3Cscript%3E", f"-H 'Cookie: _hermes_serve={bob['_hermes_serve']}'")
          assert code == "403" and "<script>" not in body, body

      with subtest("switch: same-origin POST only; the return path stays on the host"):
          own = "${urlOf alicePrivate "alice"}"
          sw = own + "/.hermes-serve-login/switch"
          cookie = f"-H 'Cookie: _hermes_serve={bob['_hermes_serve']}'"
          post = lambda url, *h: location(url, "-X POST", cookie, *[f"-H '{x}'" for x in h])
          # GET (a link, an image) does nothing.
          assert curl(sw + "?rd=/", cookie)[0] == "405"
          hdrs = machine.succeed(f"curl -s -D - -o /dev/null {cookie} '{sw}?rd=/'")
          assert "set-cookie" not in hdrs.lower(), hdrs
          # No Origin, another port host's (same site), another site's.
          assert post(sw + "?rd=/")[0] == "403"
          assert post(sw + "?rd=/", "Origin: ${urlOf alicePrivate2 "alice"}")[0] == "403"
          assert post(sw + "?rd=/", "Origin: ${urlOf alicePublic "alice"}", "Sec-Fetch-Site: same-site", "Sec-Fetch-Mode: navigate", "Sec-Fetch-Dest: document")[0] == "403"
          assert post(sw + "?rd=/", "Origin: https://evil.example", "Sec-Fetch-Site: cross-site", "Sec-Fetch-Mode: navigate", "Sec-Fetch-Dest: document")[0] == "403"
          # Return paths: only a path on this host survives.
          for rd, kept in (("%2Fa%2Fb%3Fc%3D1", "/a/b?c=1"),
                           ("https%3A%2F%2Fevil.example%2F", "/"),
                           ("%2F%2Fevil.example%2F", "/"),
                           ("%2F%5Cevil.example", "/"),
                           ("%2F%09%2Fevil.example", "/"),
                           ("%2F.hermes-serve-login%2Fsign_out", "/"),
                           ("%2F%252Ehermes-serve-login%252Fsign_out", "/"),
                           ("%2F.HERMES-SERVE-LOGIN%2Fsign_out", "/"),
                           ("javascript%3Aalert(1)", "/"),
                           ("%E0%A4%A", "/"),
                           ("", "/")):
              code, loc = post(sw + "?rd=" + rd, f"Origin: {own}")
              want = own + "/.hermes-serve-login/reselect?rd=" + urllib.parse.quote(kept, safe="")
              assert code == "303" and loc == want, (rd, code, loc, want)
          # reselect checks again (a link straight to it), and so does oauth2-proxy.
          for rd in ("https%3A%2F%2Fevil.example%2F", "%2F%2Fevil.example", "%2F%5Cevil.example"):
              code, loc = location(own + "/.hermes-serve-login/reselect?rd=" + rd)
              assert code == "302" and "prompt=select_account" in loc and "evil" not in urllib.parse.unquote(urllib.parse.unquote(loc)), (rd, code, loc)
          assert location(own + "/.hermes-serve-login/reselect?rd=%2F", "-X POST")[0] == "403"
          # bob is still signed in on alice's other port (only this host's login went).
          assert curl("${urlOf alicePrivate2 "alice"}/", f"-H 'Cookie: _hermes_serve={bob['_hermes_serve']}'")[0] == "403"

      with subtest("public port without login; wrong agent's name is no server"):
          code, body = curl("${urlOf alicePublic "alice"}/pub")
          assert code == "200" and body == "backend ${toString alicePublic}\n", (code, body)
          code, body = curl("${urlOf alicePublicExtra "alice"}/pub")
          assert code == "200" and body == "backend ${toString alicePublicExtra}\n", (code, body)
          assert curl("${urlOf alicePrivate "bob"}/")[0] == "404"
          assert curl("${urlOf alicePublic "bob"}/")[0] == "404"

      with subtest("no login cookie reaches an app; cookies stay on the port host"):
          cookies = "_hermes_serve_csrf=x; app=1; dash=tok; _xsrf=abc; __Host-hermes=f; hermes=front; _hermes_serve=" + session
          for p, url in ((${toString alicePrivate}, "${urlOf alicePrivate "alice"}/leak"), (${toString alicePublic}, "${urlOf alicePublic "alice"}/leak")):
              code, _ = curl(url, f"-H 'Cookie: {cookies}'")
              assert code == "200", (url, code)
              got = [e for e in echo_log(p) if e["path"] == "/leak"][-1]["cookie"]
              print(p, got)
              assert got == ["app=1; dash=tok; _xsrf=abc; hermes=front"], (url, got)
          hdrs = machine.succeed("curl -s -D - -o /dev/null ${urlOf alicePublic "alice"}/")
          assert "planted=1; Domain=${toString alicePublic}.alice.${domain};" in hdrs, hdrs

      with subtest("Origin: the page's own becomes the app's loopback origin"):
          for origin, seen in (("${urlOf alicePublic "alice"}", "http://127.0.0.1:${toString alicePublic}"),
                               ("http://${toString alicePublic}.alice.${domain}", "http://${toString alicePublic}.alice.${domain}"),
                               ("${urlOf alicePrivate "alice"}", "${urlOf alicePrivate "alice"}"),
                               ("https://evil.example", "https://evil.example"),
                               (None, None)):
              curl("${urlOf alicePublic "alice"}/origin", *([f"-H 'Origin: {origin}'"] if origin else []))
              e = [e for e in echo_log(${toString alicePublic}) if e["path"] == "/origin"][-1]
              assert e["origin"] == seen and e["host"] == "127.0.0.1:${toString alicePublic}", (origin, e)

      with subtest("Fetch Metadata: other origins only navigate to a private port"):
          nav = ["Sec-Fetch-Mode: navigate", "Sec-Fetch-Dest: document"]
          def fm(url, site, extra, method="GET"):
              hs = ([f"Sec-Fetch-Site: {site}"] if site else []) + extra
              return curl(url, f"-H 'Cookie: _hermes_serve={session}'", f"-X {method}", *[f"-H '{h}'" for h in hs])[0]
          url = "${urlOf alicePrivate "alice"}/fm"
          for site in ("cross-site", "same-site"):
              assert fm(url, site, nav, "POST") == "403", site
              assert fm(url, site, ["Sec-Fetch-Mode: cors", "Sec-Fetch-Dest: empty"]) == "403", site
              assert fm(url, site, ["Sec-Fetch-Mode: websocket", "Sec-Fetch-Dest: websocket"]) == "403", site
              assert fm(url, site, nav) == "200", site
          assert fm(url, "same-origin", ["Sec-Fetch-Mode: cors", "Sec-Fetch-Dest: empty"], "POST") == "200"
          assert fm("${urlOf alicePublic "alice"}/fm", "cross-site", ["Sec-Fetch-Mode: cors", "Sec-Fetch-Dest: empty"]) == "200"

      with subtest("no way around the proxy for another uid"):
          for p in (${toString alicePrivate}, ${toString alicePublic}):
              machine.succeed(f"runuser -u alice -- curl -sf -o /dev/null http://127.0.0.1:{p}/direct")
              machine.succeed(f"curl -sf -o /dev/null http://127.0.0.1:{p}/direct")
              machine.fail(f"runuser -u bob -- curl -s --max-time 5 -o /dev/null http://127.0.0.1:{p}/bypass")
              sock = f"/run/hermes-serve/{p}.sock"
              assert machine.succeed(f"stat -c '%U:%G %a' {sock}").strip() == "root:nginx 660", sock
              machine.fail(f"runuser -u bob -- curl -s --max-time 5 -o /dev/null --unix-socket {sock} http://x/bypass")
          sock = "/run/oauth2-proxy-serve.sock"
          assert machine.succeed(f"stat -c '%U:%G %a' {sock}").strip() == "root:nginx 660", sock
          machine.fail(f"runuser -u bob -- curl -s --max-time 5 -o /dev/null --unix-socket {sock} http://x/ping")
          assert not any(e["path"] == "/bypass" for p in (${toString alicePrivate}, ${toString alicePublic}) for e in echo_log(p))

      with subtest("a squatter on alice's port: 502, and it sees nothing"):
          machine.succeed("systemctl stop echo-${toString alicePrivate} echo-${toString alicePublic}")
          for p in (${toString alicePrivate}, ${toString alicePublic}):
              machine.succeed(f"systemd-run --uid=bob --unit=squat-{p} -p RuntimeDirectory=squat-{p} ${pkgs.python3}/bin/python3 ${./echo.py} {p} /run/squat-{p}/log squatter")
              machine.wait_until_succeeds(f"curl -sf -o /dev/null http://127.0.0.1:{p}/self && rm -f /run/squat-{p}/log")
          code, body = curl("${urlOf alicePrivate "alice"}/squat", f"-H 'Cookie: _hermes_serve={session}'")
          assert code == "502" and "squatter" not in body, (code, body)
          code, body = curl("${urlOf alicePublic "alice"}/squat")
          assert code == "502" and "squatter" not in body, (code, body)
          for p in (${toString alicePrivate}, ${toString alicePublic}):
              machine.fail(f"test -s /run/squat-{p}/log")
              machine.wait_until_succeeds(f"journalctl -u 'hermes-serve-fwd-{p}@*' | grep -q 'owned by uid 1002'")
          failed = machine.succeed("systemctl list-units --failed --all --plain --no-legend 'hermes-serve-fwd-*'")
          assert failed.strip() == "", failed
          machine.succeed("systemctl stop squat-${toString alicePrivate} squat-${toString alicePublic}")
          machine.succeed("systemctl start echo-${toString alicePrivate} echo-${toString alicePublic}")
          machine.wait_for_open_port(${toString alicePrivate})
          machine.wait_for_open_port(${toString alicePublic})
          code, body = curl("${urlOf alicePrivate "alice"}/back", f"-H 'Cookie: _hermes_serve={session}'")
          assert code == "200" and body == "backend ${toString alicePrivate}\n", (code, body)

      with subtest("a sign-in's code stays out of the logs"):
          def journal_of(unit):
              machine.succeed("journalctl --sync")
              return machine.succeed(f"journalctl _SYSTEMD_UNIT={unit}.service -o cat --no-pager")
          marked = "?code=marker-code&state=marker-state"
          # the login itself answers: no sign-in was started
          code, _ = curl("${urlOf alicePrivate "alice"}/.hermes-serve-login/callback" + marked)
          assert code in ("403", "500"), code
          leaks = ["oauth2-proxy"] if "marker-" in journal_of("oauth2-proxy-serve") else []
          # alice's dashboard does not run here; the ports' login is stopped
          machine.succeed("systemctl stop oauth2-proxy-serve.socket oauth2-proxy-serve.service")
          no_policy = []
          for url in ("${urlOf alicePrivate "alice"}/.hermes-serve-login/callback",
                      *(f"http://alice.${domain}:${toString port}{p}" for p in
                        ("/auth/callback", "/api/mcp/oauth/callback/x", "/webapp/gateway-connections/oauth/callback"))):
              assert curl(url + marked)[0] == "502", url
              # nor would the 502 page's next request bring the address along
              head = machine.succeed(f"curl -s -o /dev/null -D - '{url}?code=x'").lower()
              if "referrer-policy: strict-origin" not in head:
                  no_policy.append(url)
              # the dashboards' own headers are still there
              assert "serve-login" in url or ("frame-ancestors 'self'" in head and "x-frame-options: sameorigin" in head), head
          assert not no_policy, f"no Referrer-Policy on {len(no_policy)} callbacks"
          # any other page does log its failure
          assert curl("http://alice.${domain}:${toString port}/x?page=marker-page")[0] == "502"
          machine.wait_until_succeeds("journalctl _SYSTEMD_UNIT=nginx.service -o cat --no-pager | grep -F marker-page", timeout=30)
          errors = journal_of("nginx")
          leaks += [p for p in ("serve-login", "/auth/callback", "/mcp/oauth", "gateway-connections")
                    if any(p in l and ("marker-code" in l or "marker-state" in l) for l in errors.splitlines())]
          assert not leaks, f"callback queries logged: {leaks}"
          machine.succeed("systemctl start oauth2-proxy-serve.socket")

      with subtest("a paused agent's dashboard: 502 from nginx itself, no bridge, no log line"):
          cursor = machine.succeed("journalctl -n 0 --show-cursor -o cat | sed -n 's/^-- cursor: //p'").strip()
          assert cursor
          for path in ("/", "/auth/login", "/auth/callback?code=x", "/api/sessions"):
              assert curl(f"http://eve.${domain}:${toString port}{path}")[0] == "502", path
          for path in ("/auth/native/refresh", "/api/auth/ws-ticket"):
              for _ in range(10):
                  assert curl(f"http://eve.${domain}:${toString port}{path}", "-X POST")[0] == "502", path
          machine.fail("runuser -u nginx -- curl -sS --max-time 5 http://127.0.0.1:${toString (self.lib.dashboardPortFor "eve")}/")
          machine.succeed("journalctl --sync")
          seen = machine.succeed(f"journalctl --after-cursor='{cursor}' -o cat --no-pager | grep -E 'forward for eve|fwd-eve@|is down|eve\\.${domain}' || true")
          assert seen == "", seen
          machine.succeed("systemctl is-active hermes-dashboard-fwd-eve.socket")

      with subtest("the skill shows the local URLs; nothing public"):
          skill = machine.succeed(" ".join(["cat"] + [f"$(ls {d}/serve-ports/SKILL.md 2>/dev/null)" for d in skill_dirs]))
          print(skill)
          assert "http://<port>.<account>.${domain}:${toString port}/" in skill, skill
          assert "| alice | 33100-33149, 30010-30014 | 33150-33199, 30015-30019 |" in skill, skill
          assert "| bob | 33200-33249, 30020-30024 | 33250-33299, 30025-30029 |" in skill, skill
          assert "https" not in skill and "TLS" not in skill, skill
          assert certs == [] and dns_records == [], (certs, dns_records)

      with subtest("dan opted out: no ports, no skill"):
          assert not any("serve-ports" in d for d in dan_skill_dirs), dan_skill_dirs
          machine.fail("test -e /run/hermes-serve/${toString danPrivate}.sock")
          assert "| dan |" not in skill, skill
    '';
  }
)
