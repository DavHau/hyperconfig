# subtitle-ai (./default.nix) in a VM (checks.x86_64-linux.subtitle-ai):
# the real unit and package, ./front.nix in ../lan-front's vhosts (LAN port
# and the public vhost with the stub oauth2-proxy), a stub OpenSubtitles
# (legacy REST search + gzip download) and a stub OpenAI-compatible LLM
# that answers each cue as "แปล <n>" (slowly after the first batch, so the
# partial file is observable). mullvad-egress and lan-front are stubbed as
# options; the token var is made by its generator's script.
# Covered: manifest (LAN and public, no login); the subtitles request
# answers a Thai (AI) and an English entry within 2 s, with URLs on the
# vhost the client used; the .srt is partial first (translated prefix +
# notice cue to the end, no-store) and complete later (every cue, cached
# headers, Thai line rules); the English entry serves the cleaned source;
# the daily budget is kept on disk;
# the LLM request carries no tools and the cast pass; cache hit across a
# restart (no new LLM request); a title without English subtitles gets no
# entry; wrong token 404, other routes 403, traversal 400, rate limit 429;
# uid subtitle-ai gets a reset for a LAN address; only root/nginx dial the
# backend port.
# Not covered (live only): OpenSubtitles/OpenRouter themselves, the
# Mullvad tunnel, Nuvio's own handling of the partial file.
{ pkgs }:
let
  inherit (pkgs) lib;
  port = 3346;
  backendPort = 3347;
  publicPort = 8443;
  osPort = 4000;
  llmPort = 4001;
  stubs = import ../lan-front/test-stubs.nix { inherit pkgs; };
  # 300 English cues, 4 s apart, plus an ad cue; served gzipped
  stubOs = pkgs.writeText "stub-opensubtitles.py" ''
    import gzip, http.server, json, sys
    LOG = "/tmp/os.log"
    def srt():
        out = ["1\n00:00:01,000 --> 00:00:03,000\nAdvertise your product or brand here\ncontact www.OpenSubtitles.org today\n"]
        for i in range(300):
            s = 10 + i * 4
            out.append(f"{i + 2}\n00:{s // 60:02d}:{s % 60:02d},000 --> 00:{(s + 2) // 60:02d}:{(s + 2) % 60:02d},500\n<i>English line {i}.</i>\n")
        return "\n".join(out).encode("cp1252")
    BODY = gzip.compress(srt())
    class H(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            with open(LOG, "a") as f:
                f.write(self.path + "\n")
            if self.path.startswith("/search/"):
                rows = []
                if "imdbid-0209144" in self.path:
                    rows = [{
                        "IDSubtitleFile": "1953170936", "SubFormat": "srt", "SubLanguageID": "eng",
                        "IDMovieImdb": "209144", "SubSumCD": "1", "MovieReleaseName": "Memento.2000.1080p.BluRay.x264-GRP",
                        "SubDownloadsCnt": "1000", "SubEncoding": "CP1252",
                        "SubDownloadLink": "http://127.0.0.1:${toString osPort}/dl/1953170936.gz",
                    }, {
                        "IDSubtitleFile": "666", "SubFormat": "srt", "SubLanguageID": "eng",
                        "IDMovieImdb": "209144", "SubSumCD": "1", "MovieReleaseName": "Memento",
                        "SubDownloadsCnt": "99999999", "SubEncoding": "UTF-8",
                        "SubDownloadLink": "http://evil.example/x.gz",
                    }]
                body = json.dumps(rows).encode()
                ctype = "application/json"
            elif self.path == "/dl/1953170936.gz":
                body, ctype = BODY, "application/gzip"
            elif self.path.startswith("/subtitles/"):
                body, ctype = b'{"subtitles": []}', "application/json"
            else:
                self.send_response(404); self.end_headers(); return
            self.send_response(200)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
    http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
  '';
  stubLlm = pkgs.writeText "stub-llm.py" ''
    import http.server, json, re, sys, time
    LOG = "/tmp/llm.log"
    class H(http.server.BaseHTTPRequestHandler):
        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            system = body["messages"][0]["content"]
            user = body["messages"][1]["content"]
            with open(LOG, "a") as f:
                f.write(json.dumps({"auth": self.headers.get("Authorization"), "tools": "tools" in body,
                                    "model": body["model"], "reasoning": body.get("reasoning"),
                                    "cast": "JSON only" in system, "n": user.count("\n")}) + "\n")
            if "JSON only" in system:
                text = json.dumps({"characters": [{"name": "Leonard", "thai": "ลีโอนาร์ด", "gender": "male", "register": "terse"}], "terms": [], "setting": "noir"})
            else:
                part = user.split("TRANSLATE:\n", 1)[1].split("CONTEXT AFTER", 1)[0]
                ids = [int(m) for m in re.findall(r"^\[(\d+)\]", part, re.M)]
                if min(ids) > 1:
                    time.sleep(6)  # the later batches: slow, so the partial file shows
                text = "Here you go:\n" + "\n".join(f"[{i}] แปล {i}." for i in ids)
            out = json.dumps({"choices": [{"message": {"content": text}}],
                              "usage": {"prompt_tokens": 10, "completion_tokens": 20, "cost": 0.0001}}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(out)))
            self.end_headers()
            self.wfile.write(out)
    http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
  '';
  stubOptions =
    { lib, ... }:
    {
      options = {
        clan.core.vars.generators = lib.mkOption {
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
        hyper.mullvadEgress = {
          users = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
          };
          dns.services = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
          };
          tunnelOnly = lib.mkOption {
            type = lib.types.attrsOf (lib.types.listOf lib.types.str);
            default = { };
          };
          tunnels = lib.mkOption {
            type = lib.types.anything;
            default.default.interface = "wg-mullvad";
          };
        };
        hyper.lanFront.sites = lib.mkOption { type = lib.types.anything; };
      };
    };
in
pkgs.testers.runNixOSTest {
  name = "subtitle-ai";
  globalTimeout = 900;
  nodes.som =
    { config, ... }:
    let
      cfg = config.hyper.subtitleAi;
      site = config.hyper.lanFront.sites.subtitle-ai;
      vhosts = import ../lan-front/vhosts.nix { inherit lib; } {
        name = "subtitle-ai";
        inherit (cfg) port;
        inherit (site) locations lanLocations publicLocations;
        hostNames = [
          "som.lan"
          "127.0.0.1"
        ];
        public = stubs.public {
          host = cfg.publicHost;
          port = publicPort;
        };
      };
      gen = config.clan.core.vars.generators.subtitle-ai-addon;
    in
    {
      imports = [
        stubOptions
        ./default.nix
        ../../../hyperhermes/modules/exposure.nix
      ];
      disabledModules = [ ../lan-front ];
      virtualisation.memorySize = 2048;
      # what ../pi-chat-openrouter.nix declares on som
      clan.core.vars.generators.openrouter-api-key.prompts.apikey.type = "hidden";
      hyper.subtitleAi = {
        enable = true;
        publicHost = "subtitles.example";
        wait = 1;
        parallel = 4;
        extraArgs = [
          "--opensubtitles-rest"
          "http://127.0.0.1:${toString osPort}"
          "--opensubtitles-v3"
          "http://127.0.0.1:${toString osPort}"
          "--download-prefix"
          "http://127.0.0.1:${toString osPort}/dl/"
          "--llm-base-url"
          "http://127.0.0.1:${toString llmPort}/v1"
        ];
      };
      networking.firewall.enable = false;
      # a LAN gateway that is not this host, for the leak probe
      networking.defaultGateway = {
        address = "192.168.1.254";
        interface = "eth1";
      };
      services.hyperhermes.exposure = {
        enable = true;
        fetchMetadataGate.virtualHosts = [
          "subtitle-ai"
          "subtitle-ai-public"
        ];
      };
      services.nginx = {
        enable = true;
        appendHttpConfig = vhosts.httpConfig;
        inherit (vhosts) virtualHosts;
      };
      systemd.services = stubs.services { backendPort = 4999; } // {
        test-vars = {
          wantedBy = [ "multi-user.target" ];
          before = [ "subtitle-ai.service" ];
          requiredBy = [ "subtitle-ai.service" ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
          };
          script = ''
            set -eu
            if [ ! -d /run/test-vars/subtitle-ai-addon ]; then
              out=$(mktemp -d)
              (export out; PATH=${lib.makeBinPath gen.runtimeInputs}:$PATH; ${pkgs.writeShellScript "gen" gen.script})
              install -d -m 0755 /run/test-vars /run/test-vars/openrouter-api-key
              mv "$out" /run/test-vars/subtitle-ai-addon
              printf 'sk-or-test-key' > /run/test-vars/openrouter-api-key/apikey
              chmod 0400 /run/test-vars/subtitle-ai-addon/token /run/test-vars/openrouter-api-key/apikey
            fi
          '';
        };
        stub-opensubtitles = {
          wantedBy = [ "multi-user.target" ];
          before = [ "subtitle-ai.service" ];
          serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 ${stubOs} ${toString osPort}";
        };
        stub-llm = {
          wantedBy = [ "multi-user.target" ];
          before = [ "subtitle-ai.service" ];
          serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 ${stubLlm} ${toString llmPort}";
        };
      };
      users.users.probe = {
        isNormalUser = true;
        uid = 1500;
      };
      environment.systemPackages = [
        pkgs.curl
        pkgs.jq
      ];
    };
  testScript = ''
    import json, re, time
    som.wait_for_unit("nginx.service")
    som.wait_for_unit("stub-opensubtitles.service")
    som.wait_for_unit("stub-llm.service")
    som.wait_for_unit("subtitle-ai.service")
    som.wait_for_open_port(${toString backendPort}, timeout=120)
    som.wait_for_open_port(${toString osPort})
    som.wait_for_open_port(${toString llmPort})
    som.wait_for_unit("stub-oauth2.service")

    tok = som.succeed("cat /run/test-vars/subtitle-ai-addon/token").strip()
    assert re.fullmatch(r"[0-9a-f]{48}", tok), "token shape"
    lan = "http://127.0.0.1:${toString port}"
    lh = "-H 'Host: som.lan'"
    pub = "http://127.0.0.1:${toString publicPort}"
    ph = "-H 'Host: subtitles.example'"

    def code(args):
        return som.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' {args} || true").strip()

    def parse_srt(text):
        cues = []
        for block in re.split(r"\n\s*\n", text.strip()):
            lines = block.split("\n")
            if len(lines) >= 3:
                cues.append((lines[1], "\n".join(lines[2:])))
        return cues

    with subtest("manifest on the LAN and public, no login"):
        for base, h in [(lan, lh), (pub, ph)]:
            m = json.loads(som.succeed(f"curl -sf {h} {base}/token/{tok}/manifest.json"))
            assert m["resources"] == ["subtitles"] and "tt" in m["idPrefixes"], m
            assert m["catalogs"] == [], m

    with subtest("subtitles request answers Thai + English within 2 s"):
        extra = "videoHash=0123456789abcdef&videoSize=1717986918&filename=Memento.2000.1080p.BluRay.x264-GRP.mkv"
        t0 = time.monotonic()
        out = som.succeed(f"curl -sf -m 10 -w '\\n%{{time_total}}' {ph} '{pub}/token/{tok}/subtitles/movie/tt0209144/{extra}.json'")
        body, took = out.rsplit("\n", 1)
        assert float(took) < 2.0, took
        subs = json.loads(body)["subtitles"]
        langs = {s["lang"]: s for s in subs}
        assert set(langs) == {"tha", "eng"}, subs
        assert langs["tha"]["label"] == "Thai (AI)", subs
        tha_url = langs["tha"]["url"]
        assert tha_url.startswith(f"https://subtitles.example/token/{tok}/sub/") and tha_url.endswith(".tha.srt"), tha_url
        path = tha_url.removeprefix("https://subtitles.example")
        # the same title on the LAN: same job, LAN URLs
        lsubs = json.loads(som.succeed(f"curl -sf -m 10 {lh} '{lan}/token/{tok}/subtitles/movie/tt0209144/{extra}.json'"))["subtitles"]
        assert lsubs[0]["url"].startswith(f"http://som.lan:${toString port}/token/{tok}/sub/"), lsubs
        assert lsubs[0]["url"].endswith(path.split("/sub/")[1]), (lsubs, path)

    with subtest("the .srt is partial first: translated prefix + notice to the end"):
        # the cast pass and the first batch are answered at once, the later
        # batches after 6 s each
        som.wait_until_succeeds("test $(grep -c '\"cast\": false' /tmp/llm.log) -ge 2", timeout=60)
        time.sleep(1)
        hdrs = som.succeed(f"curl -sf -D - -o /tmp/partial.srt {ph} '{pub}{path}'")
        assert "no-store" in hdrs.lower() and "x-subtitle-partial: 1" in hdrs.lower(), hdrs
        cues = parse_srt(som.succeed("cat /tmp/partial.srt"))
        assert 1 <= len(cues) < 300, len(cues)
        assert "re-select" in cues[-1][1] and "กำลังแปล" in cues[-1][1], cues[-1]
        assert len(cues) > 1 and cues[0][1] == "แปล 1", cues[:2]
        # the notice starts after the last translated cue and runs past the film
        assert cues[-1][0].split(" --> ")[0] >= cues[-2][0].split(" --> ")[1], cues[-2:]
        assert cues[-1][0].split(" --> ")[1] >= "01:00:00,000", cues[-1]

    with subtest("the .srt is complete later"):
        som.wait_until_succeeds(f"curl -sf -D - -o /dev/null {ph} '{pub}{path}' | grep -qi 'max-age=86400'", timeout=120)
        text = som.succeed(f"curl -sf {ph} '{pub}{path}'")
        cues = parse_srt(text)
        assert len(cues) == 300, len(cues)
        assert all(not c[1].endswith(".") for c in cues), "full stop kept"
        assert cues[0][1] == "แปล 1" and cues[-1][1] == "แปล 300", (cues[0], cues[-1])
        assert "re-select" not in text and "Advertise" not in text
        assert cues[0][0] == "00:00:10,000 --> 00:00:12,500", cues[0]

    with subtest("the English entry serves the cleaned source"):
        eng = som.succeed(f"curl -sf {ph} '{pub}{path.replace('.tha.srt', '.eng.srt')}'")
        ec = parse_srt(eng)
        assert len(ec) == 300 and ec[0][1] == "English line 0.", ec[:2]

    with subtest("LLM requests: key, model, no tools, no reasoning, cast pass first"):
        reqs = [json.loads(l) for l in som.succeed("cat /tmp/llm.log").splitlines()]
        assert reqs[0]["cast"] is True, reqs[0]
        assert all(e["auth"] == "Bearer sk-or-test-key" for e in reqs)
        assert all(e["model"] == "anthropic/claude-haiku-5.5" for e in reqs)
        assert not any(e["tools"] for e in reqs)
        assert all(e["reasoning"] == {"enabled": False} for e in reqs)
        dl = som.succeed("cat /tmp/os.log")
        assert "moviehash-0123456789abcdef" in dl and "/dl/1953170936.gz" in dl, dl
        assert "evil" not in dl

    with subtest("cache hit across a restart: no new LLM request"):
        n = len(som.succeed("cat /tmp/llm.log").splitlines())
        som.succeed("systemctl restart subtitle-ai.service")
        som.wait_for_open_port(${toString backendPort}, timeout=60)
        som.succeed(f"curl -sf -m 10 {ph} '{pub}/token/{tok}/subtitles/movie/tt0209144/{extra}.json'")
        hdrs = som.succeed(f"curl -sf -D - -o /tmp/again.srt -m 10 {ph} '{pub}{path}'")
        assert "max-age=86400" in hdrs, hdrs
        assert len(parse_srt(som.succeed("cat /tmp/again.srt"))) == 300
        # another file of the same title (other hash) reuses the source's translation
        som.succeed(f"curl -sf -m 10 {ph} '{pub}/token/{tok}/subtitles/movie/tt0209144/filename=Memento.2000.1080p.BluRay.x264-GRP.mkv.json'")
        assert len(som.succeed("cat /tmp/llm.log").splitlines()) == n
        som.succeed("ls /var/lib/subtitle-ai/subs/ | grep -q 'os1953170936.tha.anthropic-claude-haiku-5-5.srt'")
        budget = json.loads(som.succeed("cat /var/lib/subtitle-ai/budget.json"))
        assert budget["n"] == 1 and budget["cost"] > 0, budget
        assert som.succeed("stat -c %U:%a /var/lib/subtitle-ai").strip() == "subtitle-ai:700"

    with subtest("a title without English subtitles gets no entry"):
        out = json.loads(som.succeed(f"curl -sf -m 10 {ph} '{pub}/token/{tok}/subtitles/movie/tt0111161.json'"))
        assert out["subtitles"] == [], out

    with subtest("wrong token, other routes, traversal"):
        bad = "0" * 48
        assert code(f"{ph} '{pub}/token/{bad}/manifest.json'") == "404"
        assert code(f"{ph} '{pub}/token/{bad}/subtitles/movie/tt0209144.json'") == "404"
        for p in ["/", "/healthz", f"/token/{tok}/", f"/token/{tok}/sub/x.srt", f"/token/{tok}/stream/movie/tt0209144.json",
                  f"/token/{tok}/subtitles/movie/abc.json", "/token/short/manifest.json"]:
            for base, h in [(lan, lh), (pub, ph)]:
                c = code(f"{h} '{base}{p}'")
                assert c in ("403", "307"), (p, base, c)
        for p in [f"/token/{tok}/subtitles/movie/tt0209144/..%2f..%2fx.json",
                  f"/token/{tok}/sub/%2e%2e/{'a' * 32}.tha.srt"]:
            assert code(f"--path-as-is {ph} '{pub}{p}'") in ("400", "403"), p

    with subtest("rate limit"):
        codes = som.succeed(
            f"for i in $(seq 1 80); do curl -s -o /dev/null -w '%{{http_code}}\\n' {ph} '{pub}/token/{tok}/manifest.json'; done"
        ).split()
        assert codes[0] == "200" and "429" in codes, codes

    with subtest("egress: uid subtitle-ai gets a reset for the LAN"):
        out = som.succeed(
            "runuser -u subtitle-ai -- ${pkgs.python3}/bin/python3 -c "
            "'import socket\ntry:\n socket.create_connection((\"192.168.1.254\", 80), 2)\n print(\"connected\")\n"
            "except Exception as e:\n print(type(e).__name__)'"
        ).strip()
        assert out == "ConnectionRefusedError", out

    with subtest("backend port: only root and nginx dial it"):
        som.fail("runuser -u probe -- curl -sS -m 5 http://127.0.0.1:${toString backendPort}/healthz")
        som.succeed("curl -sf -m 5 http://127.0.0.1:${toString backendPort}/healthz")
  '';
}
