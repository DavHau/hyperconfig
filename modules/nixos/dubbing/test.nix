# AI dubbing in two VMs (checks.x86_64-linux.dubbing): `som` runs dubd
# (./default.nix) behind Webtor's lan-front vhosts as som renders them
# (../lan-front/vhosts.nix with the locations ./default.nix sets, the stub
# oauth2-proxy of ../lan-front/test-stubs.nix, the Fetch Metadata gate),
# a stub Webtor (./test-webtor.py: API export link + /torrent-http-proxy/
# file); `vit` runs dub-worker (./worker.nix) with the stub stage over
# the test network, the clan vars made by their generator scripts (the
# shared worker token copied to vit, as clan's shared var).
# Covered: a job created the way the Webtor button does (GET /dub/new,
# which has no IMDb field, then the same-origin POST without an id) gets
# its Stremio video id by itself (bitmagnet asked first, then the file
# name in a stub Cinemeta: an episode id tt..:S:E) and the add-on lists it; fetch, prepare (video copied into HLS),
# the whole-film tasks and the voice chunks through the worker; the dub
# playlist grows chunk by chunk (EVENT, no ENDLIST) and the master's
# video/original playlists stop at the dubbed position; ENDLIST once done;
# segments and the sample playlist play (ffprobe through nginx); the dub
# track on the film's timeline (one init, tfdt = running time, dashboard
# and add-on playlists); the dashboard player in headless Chromium while
# dubbing and once done (seeks across chunks, track switch keeps the
# position, the sample shows picture + dub and stops at the chunk's end); the
# Stremio stream entry; the GPU politeness (a yield unit going active
# stops the stage, the task goes back, the job finishes after it stops);
# auth: no session -> 307 for the dashboard, API and HLS; POST without
# X-Dub-Request 403; a cross-site POST refused by the gate; the add-on
# only with its token; dot segments refused; the worker API 401 without or
# with a wrong token; som's own address cannot reach the worker port
# (IPAddressAllow), another uid cannot open dubd's unix socket;
# intermediates deleted after completion, job deletion removes its files;
# listener markers in the browser (M, Enter/Esc, reload, list, seek, delete;
# on an emulated phone: taps on Mark, a type, Save/Cancel, a one-tap chip)
# and their API behind the gate (no session 307, no header 403, cross-site
# 403); a clip job (a section only, cut from Webtor's link with Range
# requests) with the file's German track as reference rendition, kept out
# of the add-on.
# Not covered: dubd's Mullvad egress (`tunnel` off here; its tunnelOnly
# allowlist, Webtor's and bitmagnet's loopback ports, is checked by eval
# only), real models and GPU (stub stage, no NVIDIA), Webtor itself
# (../webtor/native-test.nix), the "Dub (AI)" form's rendering in the real
# web-ui (its template is parse-checked in ../webtor/web-ui.nix), yggdrasil,
# ZFS (a plain directory), Nuvio's player.
{ pkgs }:
let
  inherit (pkgs) lib;
  publicPort = 8443;
  host = "webtor.example";
  stubs = import ../lan-front/test-stubs.nix { inherit pkgs; };
  film =
    pkgs.runCommand "dub-test-film.mkv" { nativeBuildInputs = [ pkgs.ffmpeg-headless ]; }
      ''
        ffmpeg -loglevel error -f lavfi -i testsrc2=size=320x240:rate=25:d=150 -f lavfi -i "sine=f=300:d=150" \
          -f lavfi -i "sine=f=500:d=150" -map 0 -map 1 -map 2 \
          -c:v libx264 -preset ultrafast -g 50 -c:a aac -metadata:s:a:0 language=eng -metadata:s:a:1 language=ger -f matroska $out
      '';
  ih = "0123456789abcdef0123456789abcdef01234567";
  # the dashboard in a headless Chromium (../../../pkgs/dubbing/tests/browser_check.py):
  # the page's https URLs are served from the plain-HTTP test vhost
  # through the DevTools pipe, with the stub session's cookie
  dubTests = ../../../pkgs/dubbing/tests;
  dubbingPkg = pkgs.callPackage ../../../pkgs/dubbing { };
  reach = "--map https://${host}=http://127.0.0.1:${toString publicPort} --header 'Host: ${host}' --header 'Cookie: _stub_session=ok'";
  browserCheck = pkgs.writeShellScript "dub-browser-check" ''
    exec ${lib.getExe pkgs.python3} ${dubTests}/browser_check.py --chromium ${lib.getExe pkgs.chromium} \
      --url https://${host}/dub/ ${reach} "$@"
  '';
  timelineCheck = pkgs.writeShellScript "dub-timeline-check" ''
    PYTHONPATH=${dubbingPkg}/lib/dubbing exec ${lib.getExe pkgs.python3} ${dubTests}/timeline_check.py "$1" ${reach}
  '';
  # the file name of Dave's example (Webtor without metadata for it)
  nathan = "Nathan.For.You.S01E01.720p.HDTV.x264-LMAO.mkv";
  # what the clan module provides (the subset ./default.nix and ./worker.nix use)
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
        hyper.lanFront.sites = lib.mkOption { type = lib.types.anything; };
        # ../mullvad-egress (dubd's tunnel; off in the test)
        hyper.mullvadEgress = lib.mkOption {
          type = lib.types.anything;
          default = { };
        };
        hyper.webtor.port = lib.mkOption { default = 3340; };
        hyper.webtor.publicHost = lib.mkOption { default = host; };
        boot.zfs.package = lib.mkOption { default = pkgs.coreutils; };
      };
    };
  makeVars =
    gens:
    lib.concatStrings (
      lib.mapAttrsToList (n: g: ''
        if [ ! -d /run/test-vars/${n} ]; then
          out=$(mktemp -d)
          (export out; PATH=${lib.makeBinPath (g.runtimeInputs or [ ])}:${pkgs.coreutils}/bin:${pkgs.bash}/bin; ${pkgs.writeShellScript "gen-${n}" g.script})
          chmod 0755 "$out"; chmod 0644 "$out"/*
          mv "$out" /run/test-vars/${n}
        fi
      '') gens
    );
  testVars = gens: before: {
    wantedBy = [ "multi-user.target" ];
    inherit before;
    requiredBy = before;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      set -eu
      install -d -m 0755 /run/test-vars
      ${makeVars gens}
    '';
  };
in
pkgs.testers.runNixOSTest {
  name = "dubbing";
  globalTimeout = 2400;
  node.specialArgs.inputs = { };
  nodes.som =
    { config, nodes, ... }:
    let
      site = config.hyper.lanFront.sites.webtor;
      vhosts = import ../lan-front/vhosts.nix { inherit lib; } {
        name = "webtor";
        port = 3360;
        # Webtor's own app stands in as the stub backend on /
        locations = site.locations // {
          "/".return = "200 webtor-app";
        };
        inherit (site) publicLocations;
        hostNames = [ "som.lan" ];
        public = stubs.public {
          inherit host;
          port = publicPort;
        };
      };
    in
    {
      imports = [
        stubOptions
        ./default.nix
        ../../../hyperhermes/modules/exposure.nix
      ];
      virtualisation = {
        memorySize = 3072;
        diskSize = 4096;
        cores = 2;
      };
      # the stub Webtor holds the agents' key
      clan.core.vars.generators.webtor-api = {
        files.key = { };
        runtimeInputs = [ pkgs.util-linux ];
        script = "uuidgen -r | tr -d '\\n' > $out/key";
      };
      hyper.dubbing = {
        enable = true;
        dataset = null;
        minFree = "0";
        workerListen = "${config.networking.primaryIPAddress}:3370";
        workerPeers = [ nodes.vit.networking.primaryIPAddress ];
        workerInterface = "eth1";
        chunkSeconds = 30;
        firstChunkSeconds = 20;
        # the stub Webtor also answers bitmagnet's and Cinemeta's lookups;
        # no Mullvad tunnel in the test (loopback only)
        bitmagnetUrl = "http://127.0.0.1:3340/graphql";
        cinemetaUrl = "http://127.0.0.1:3340";
        tunnel = false;
      };
      systemd.services.test-vars = testVars config.clan.core.vars.generators [
        "dubd.service"
        "stub-webtor.service"
      ];
      systemd.services.stub-webtor = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = "${lib.getExe pkgs.python3} ${./test-webtor.py} 3340 /run/test-vars/webtor-api/key ${film}";
      };
      services.hyperhermes.exposure = {
        enable = true;
        fetchMetadataGate.virtualHosts = [ "webtor-public" ];
      };
      services.nginx = {
        enable = true;
        appendHttpConfig = vhosts.httpConfig;
        inherit (vhosts) virtualHosts;
      };
      systemd.services.stub-oauth2 = (stubs.services { backendPort = 1; }).stub-oauth2;
      networking.nftables.enable = true;
      networking.firewall.enable = true;
      users.users.probe = {
        isNormalUser = true;
        uid = 1500;
      };
      environment.systemPackages = [
        pkgs.curl
        pkgs.jq
        pkgs.ffmpeg-headless
      ];
    };
  nodes.vit =
    { config, nodes, ... }:
    {
      imports = [
        stubOptions
        ./worker.nix
      ];
      virtualisation.memorySize = 1536;
      hyper.dubWorker = {
        enable = true;
        server = "http://${nodes.som.networking.primaryIPAddress}:3370";
        serverAddress = nodes.som.networking.primaryIPAddress;
        gpu = false;
        yieldUnits = [ "gpu-hog.service" ];
        environment.DUB_STUB_DELAY = "3";
      };
      # the worker starts once the test has copied som's token here
      systemd.services.dub-worker.wantedBy = lib.mkForce [ ];
      # stands in for llama-swap / the voice assistant holding the GPU
      systemd.services.gpu-hog.serviceConfig.ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
      environment.systemPackages = [ pkgs.curl ];
    };

  testScript = ''
    import json, time
    start_all()
    som.wait_for_unit("test-vars.service")
    som.wait_for_unit("nginx.service")
    som.wait_for_unit("stub-webtor.service")
    som.wait_for_unit("dubd.socket")
    som.wait_for_unit("dubd-worker.socket")
    som.wait_for_open_port(3340)

    pub = "http://127.0.0.1:${toString publicPort}"
    ph = "-H 'Host: ${host}'"
    ok = ph + " -H 'Cookie: _stub_session=ok'"
    dub = ok + " -H 'X-Dub-Request: 1' -H 'Content-Type: application/json'"
    def code(args):
        return som.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' {args} || true").strip()
    def api(path):
        return json.loads(som.succeed(f"curl -sf {ok} {pub}/dub/api/{path}"))

    with subtest("vit gets the shared worker token (clan's shared var)"):
        tok = som.succeed("cat /run/test-vars/dubbing-worker/token").strip()
        vit.succeed(f"install -d -m 0755 /run/test-vars/dubbing-worker && printf %s {tok} > /run/test-vars/dubbing-worker/token")
        vit.succeed("systemctl start dub-worker.service")

    with subtest("auth: the gate, the request header, the add-on token"):
        for p in ["/dub/", "/dub/api/jobs", "/dub/hls/1/master.m3u8", "/dub/new?infohash=x"]:
            assert code(f"{ph} {pub}{p}") == "307", p
        assert code(f"{ok} -X POST -d '{{}}' {pub}/dub/api/jobs") == "403"
        assert code(f"{dub} -H 'Sec-Fetch-Site: cross-site' -H 'Sec-Fetch-Mode: cors' -X POST -d '{{}}' {pub}/dub/api/jobs") == "403"
        addon = api("addon")["manifest"]
        atok = addon.split("/addon/")[1].split("/")[0]
        assert code(f"{ph} {pub}/dub/addon/{atok}/manifest.json") == "200"
        assert code(f"{ph} {pub}/dub/addon/00000000-0000-4000-8000-000000000000/manifest.json") == "404"
        assert code(f"{ph} -X POST {pub}/dub/addon/{atok}/manifest.json") == "403"
        # a dot segment never serves anything: refused (400), normalised out of
        # the add-on's location into the gate (307), or inside it unknown (404)
        c = code(f"{ph} --path-as-is {pub}/dub/addon/{atok}/../api/jobs")
        assert c in ("307", "400", "404"), c
        c = code(f"{ph} {pub}/dub/addon/{atok}/hls/1/%2e%2e/x")
        assert c in ("307", "400", "404"), c
        c = code(f"{ph} --path-as-is {pub}/dub/addon/{atok}/hls/../../../api/jobs")
        assert c in ("307", "400", "404"), c
        assert code(f"{ok} -X POST {pub}/dub/api/jobs -H 'X-Dub-Request: 1' -d '{{\"infohash\":\"x;rm -rf y\",\"content\":\"0\",\"lang\":\"th\"}}'") == "400"

    with subtest("auth: the worker API and the unix socket"):
        somip = som.succeed("ip -4 -o addr show eth1 | awk '{print $4}' | cut -d/ -f1").strip()
        vit.succeed(f"[ $(curl -s -o /dev/null -w '%{{http_code}}' -X POST http://{somip}:3370/worker/v1/lease) = 401 ]")
        vit.succeed(f"[ $(curl -s -o /dev/null -w '%{{http_code}}' -H 'Authorization: Bearer wrong' -X POST http://{somip}:3370/worker/v1/lease) = 401 ]")
        # som's own address is not a worker peer: IPAddressAllow drops it
        som.fail(f"curl -s -m 5 -o /dev/null http://{somip}:3370/worker/v1/lease")
        som.fail("runuser -u probe -- curl -s -m 5 --unix-socket /run/dubd/ui.sock http://x/dub/api/jobs")

    with subtest("a job from the Webtor button: /dub/new (no id field), then the same-origin POST"):
        page = som.succeed(f"curl -sf {ok} '{pub}/dub/new?infohash=${ih}&content=0&lang=th&title=${nathan}'")
        assert "IMDb" not in page and 'id="vid"' not in page, page
        js = som.succeed(f"curl -sf {ok} {pub}/dub/static/app.js")
        assert "'#vid'" not in js and "IMDb" not in js
        # what the button's form carries for a file Webtor has no metadata for
        r = json.loads(som.succeed(f"curl -sf {dub} -H 'Sec-Fetch-Site: same-origin' -X POST {pub}/dub/api/jobs -d '{{\"infohash\":\"${ih}\",\"content\":\"0\",\"lang\":\"th\",\"title\":\"${nathan}\",\"torrent\":\"Nathan.For.You.S01.720p.HDTV\",\"video_id\":\"\",\"series_id\":\"\"}}'"))
        assert r["id"] == 1 and r["created"], r

    with subtest("dubd links the job to Nuvio by itself: bitmagnet, then the name in Cinemeta"):
        som.wait_until_succeeds(f"curl -sf {ok} {pub}/dub/api/jobs/1 | jq -e '.video_id == \"tt2297757:1:1\"'", timeout=60)
        j = api("jobs/1")
        assert j["display_title"] == "Nathan for You S1E1" and j["link"] == {"state": "linked", "source": "cinemeta"}, j
        som.succeed("journalctl -u stub-webtor -o cat | grep -q 'bitmagnet asked for.*${ih}'")
        som.succeed("journalctl -u stub-webtor -o cat | grep -q 'cinemeta asked for Nathan For You'")
        # the same again is the same job; a malformed hint is dropped, not stored
        assert json.loads(som.succeed(f"curl -sf {dub} -X POST {pub}/dub/api/jobs -d '{{\"infohash\":\"${ih}\",\"content\":\"0\",\"lang\":\"th\",\"series_id\":\"tt1;x\",\"video_id\":\"tt9999999<b>\"}}'"))["created"] is False
        assert api("jobs/1")["video_id"] == "tt2297757:1:1"

    with subtest("the dub grows chunk by chunk; the video stops at the dubbed position"):
        som.wait_until_succeeds(f"curl -sf {ok} {pub}/dub/api/jobs/1 | jq -e '.stage == \"voice\"'", timeout=600)
        seen = []
        deadline = time.time() + 300
        while time.time() < deadline:
            j = api("jobs/1")
            n = som.succeed(f"curl -sf {ok} {pub}/dub/hls/1/dub.m3u8 | grep -c m4s || true").strip()
            if not seen or seen[-1] != n:
                seen.append(n)
                if j["state"] != "done" and int(n) > 0:
                    pl = som.succeed(f"curl -sf {ok} {pub}/dub/hls/1/dub.m3u8")
                    assert "#EXT-X-PLAYLIST-TYPE:EVENT" in pl and "#EXT-X-ENDLIST" not in pl, pl
                    vid = som.succeed(f"curl -sf {ok} {pub}/dub/hls/1/video.m3u8")
                    total = sum(float(l[8:].split(",")[0]) for l in vid.splitlines() if l.startswith("#EXTINF:"))
                    assert total < 150 - 5 and total < j["dubbed_until"] + 7, (total, j["dubbed_until"])
            if len(seen) >= 3:
                break
            time.sleep(1)
        print("dub segments seen:", seen)
        assert len([s for s in seen if int(s) > 0]) >= 2, seen

    with subtest("the sample and the add-on entry while dubbing"):
        j = api("jobs/1")
        assert j["sample_chunk"] is not None
        som.succeed(f"curl -sf {ok} {pub}/dub/hls/1/sample/{j['sample_chunk']}.m3u8 | grep -q ENDLIST")
        # Stremio sends series ids percent-encoded (tt..%3AS%3AE)
        s = json.loads(som.succeed(f"curl -sf {ph} {pub}/dub/addon/{atok}/stream/series/tt2297757%3A1%3A1.json"))
        assert s["streams"] and "dub (AI)" in s["streams"][0]["name"], s
        assert "Nathan for You S1E1" in s["streams"][0]["title"], s
        assert s["streams"][0]["url"].endswith("/dub-only/master.m3u8")
        # another episode: answered, empty
        s = json.loads(som.succeed(f"curl -sf {ph} {pub}/dub/addon/{atok}/stream/series/tt2297757%3A1%3A2.json"))
        assert s == {"streams": []}, s

    with subtest("GPU politeness: a busy GPU stops the stage, the task goes back"):
        vit.succeed("systemctl start gpu-hog.service")
        som.wait_until_succeeds(f"curl -sf {ok} {pub}/dub/api/jobs | jq -e '.gpu.gpu.yielding == true'", timeout=60)
        n1 = som.succeed(f"curl -sf {ok} {pub}/dub/hls/1/dub.m3u8 | grep -c m4s || true").strip()
        time.sleep(15)
        n2 = som.succeed(f"curl -sf {ok} {pub}/dub/hls/1/dub.m3u8 | grep -c m4s || true").strip()
        assert api("jobs/1")["state"] != "done"
        # at most the chunk that was already uploaded gets mixed
        print("while yielding:", n1, n2)

    with subtest("browser, while dubbing: seek inside the dubbed range, the sample plays"):
        # the GPU is held, so the dubbed range stands still while the browser looks
        som.succeed("${browserCheck} --job 1 --sample >&2")
        vit.succeed("systemctl stop gpu-hog.service")

    with subtest("done: ENDLIST, every track complete, intermediates gone"):
        som.wait_until_succeeds(f"curl -sf {ok} {pub}/dub/api/jobs/1 | jq -e '.state == \"done\"'", timeout=600)
        for t in ["dub", "video", "orig"]:
            som.succeed(f"curl -sf {ok} {pub}/dub/hls/1/{t}.m3u8 | tail -1 | grep -qx '#EXT-X-ENDLIST'")
        m = som.succeed(f"curl -sf {ok} {pub}/dub/hls/1/master.m3u8")
        assert 'TYPE=AUDIO' in m and 'LANGUAGE="th"' in m and 'NAME="Original"' in m, m
        # the dub track covers the film and its segments play (init + segment through nginx)
        pl = som.succeed(f"curl -sf {ok} {pub}/dub/hls/1/dub.m3u8")
        total = sum(float(l[8:].split(",")[0]) for l in pl.splitlines() if l.startswith("#EXTINF:"))
        assert abs(total - 150) < 3, total
        uris = [l.split("${host}")[1] for l in pl.splitlines() if l.startswith("https://")]
        init = pl.split('URI="')[1].split('"')[0].split("${host}")[1]
        som.succeed(f"curl -sf {ok} {pub}{init} > /tmp/a.mp4 && curl -sf {ok} {pub}{uris[-1]} >> /tmp/a.mp4")
        out = som.succeed("ffprobe -v error -show_entries stream=codec_name -of csv=p=0 /tmp/a.mp4").strip()
        assert out == "aac", out
        files = som.succeed("ls /var/lib/dubbing/jobs/1")
        assert "audio.flac" not in files and "vocals.flac" not in files and "chunks" not in files, files
        assert "hls" in files

    with subtest("dub track on the film's timeline: one init, tfdt = running time (dashboard and add-on)"):
        som.succeed("${timelineCheck} https://${host}/dub/hls/1/dub.m3u8 >&2")
        som.succeed(f"${timelineCheck} https://${host}/dub/addon/{atok}/hls/1/dub-only/dub.m3u8 >&2")

    with subtest("browser, done: seeks across the film (chunk 3+), track switch, sample, markers"):
        som.succeed("${browserCheck} --job 1 --sample --markers >&2")

    with subtest("browser, phone: Mark button, form with Save/Cancel, one-tap chips, list (touch, portrait)"):
        som.succeed("${browserCheck} --job 1 --mobile >&2")

    with subtest("markers API: the gate, the request header, agents read JSON"):
        mk = f"{pub}/dub/api/jobs/1/markers"
        assert code(f"{ph} {mk}") == "307"
        assert code(f"{ph} -X POST -d '{{}}' {mk}") == "307"
        assert code(f"{ok} -X POST -d '{{\"t\":5,\"type\":\"tone\"}}' {mk}") == "403"
        assert code(f"{dub} -H 'Sec-Fetch-Site: cross-site' -H 'Sec-Fetch-Mode: cors' -X POST -d '{{\"t\":5,\"type\":\"tone\"}}' {mk}") == "403"
        assert code(f"{dub} -X POST -d '{{\"t\":5,\"type\":\"bogus\"}}' {mk}") == "400"
        m = json.loads(som.succeed(f"curl -sf {dub} -H 'Sec-Fetch-Site: same-origin' -X POST -d '{{\"t\":5.5,\"type\":\"missing voice\",\"comment\":\"x\"}}' {mk}"))
        assert m["t"] == 5.5 and m["type"] == "missing voice", m
        assert code(f"{ok} -X DELETE {mk}/{m['id']}") == "403"
        assert [x["id"] for x in api("jobs/1/markers")["markers"]] == [m["id"]]
        # the add-on's ungated path never reaches the API
        c = code(f"{ph} {pub}/dub/addon/{atok}/api/jobs/1/markers")
        assert c == "404", c

    with subtest("re-dub a done job from voice: new generation, stale results 410, markers kept, dub replaced"):
        rd = f"{pub}/dub/api/jobs/1/redub"
        assert code(f"{ph} -X POST -d '{{}}' {rd}") == "307"
        assert code(f"{ok} -X POST -d '{{}}' {rd}") == "403"
        assert code(f"{dub} -H 'Sec-Fetch-Site: cross-site' -H 'Sec-Fetch-Mode: cors' -X POST -d '{{}}' {rd}") == "403"
        assert code(f"{dub} -X POST -d '{{\"from\":\"separate\"}}' {rd}") == "400"
        j0 = api("jobs/1")
        assert j0["made_with"] == {"stub": len(j0["chunks"])}, j0["made_with"]
        old_pl = som.succeed(f"curl -sf {ok} {pub}/dub/hls/1/dub.m3u8")
        old_uris = [l.rsplit("/", 1)[1] for l in old_pl.splitlines() if l.startswith("https://")]
        nmark = len(api("jobs/1/markers")["markers"])
        # the next voice chunks say recipe R2 (the stub stage's stand-in for a new recipe);
        # the worker holds the GPU-hog-free queue, so stop it until the re-dub is in
        vit.succeed("systemctl stop dub-worker.service")
        vit.succeed("mkdir -p /run/systemd/system/dub-worker.service.d && printf '[Service]\\nEnvironment=DUB_STUB_RECIPE=R2 DUB_STUB_DELAY=8\\n' > /run/systemd/system/dub-worker.service.d/recipe.conf && systemctl daemon-reload")
        r = json.loads(som.succeed(f"curl -sf {dub} -H 'Sec-Fetch-Site: same-origin' -X POST -d '{{\"from\":\"voice\"}}' {rd}"))
        assert r["generation"] == 1 and r["from"] == "voice" and r["redo"] == ["separate", "voice"], r
        j = api("jobs/1")
        assert j["redub"]["active"] and j["state"] == "active" and j["playable"], j
        assert len(api("jobs/1/markers")["markers"]) == nmark, "markers kept"
        # the old dub still plays while it is re-dubbed
        pl = som.succeed(f"curl -sf {ok} {pub}/dub/hls/1/dub.m3u8")
        assert [l.rsplit("/", 1)[1] for l in pl.splitlines() if l.startswith("https://")] == old_uris
        som.succeed(f"curl -sf {ok} {pub}/dub/hls/1/master.m3u8 | grep -q dub.m3u8")
        vit.succeed("systemctl start dub-worker.service")
        # a voice task of the new generation, leased: re-dub again under it ->
        # the old task's results are refused (410) and the worker withdraws
        som.wait_until_succeeds(f"curl -sf {ok} {pub}/dub/api/jobs/1 | jq -e '.tasks[\"voice:0\"].state == \"leased\"'", timeout=300)
        cursor = vit.succeed("journalctl -u dub-worker -n 0 --show-cursor -o cat | sed -n 's/^-- cursor: //p'").strip()
        r = json.loads(som.succeed(f"curl -sf {dub} -X POST -d '{{\"from\":\"voice\"}}' {rd}"))
        assert r["generation"] == 2 and r["redo"] == ["voice"], r
        vit.wait_until_succeeds(f"journalctl -u dub-worker --after-cursor='{cursor}' -o cat | grep -q 'withdrawn'", timeout=60)
        som.succeed("journalctl -u dubd -o cat | grep -q 're-dub 2 from voice'")
        som.wait_until_succeeds(f"curl -sf {ok} {pub}/dub/api/jobs/1 | jq -e '.state == \"done\"'", timeout=600)
        j = api("jobs/1")
        assert j["made_with"] == {"recipe R2 · stub": len(j["chunks"])}, j["made_with"]
        assert not j["redub"]["active"] and j["generation"] == 2, j["redub"]
        assert len(api("jobs/1/markers")["markers"]) == nmark, "markers kept"
        pl = som.succeed(f"curl -sf {ok} {pub}/dub/hls/1/dub.m3u8")
        new_uris = [l.rsplit("/", 1)[1] for l in pl.splitlines() if l.startswith("https://")]
        assert new_uris and all(u.startswith("fg2-") for u in new_uris), new_uris[:3]
        assert pl.rstrip().endswith("#EXT-X-ENDLIST")
        total = sum(float(l[8:].split(",")[0]) for l in pl.splitlines() if l.startswith("#EXTINF:"))
        assert abs(total - 150) < 3, total
        files = som.succeed("ls /var/lib/dubbing/jobs/1/hls/dub").split()
        assert not set(old_uris) & set(files), "the old fragments are swept"
        som.succeed("${timelineCheck} https://${host}/dub/hls/1/dub.m3u8 >&2")

    with subtest("re-dub from translate: a new translation, then new voices"):
        r = json.loads(som.succeed(f"curl -sf {dub} -X POST -d '{{\"from\":\"translate\"}}' {pub}/dub/api/jobs/1/redub"))
        assert r["redo"] == ["separate", "translate", "voice"] and r["generation"] == 3, r
        som.wait_until_succeeds(f"curl -sf {ok} {pub}/dub/api/jobs/1 | jq -e '.state == \"done\" and .generation == 3'", timeout=600)
        j = api("jobs/1")
        assert j["passes_made_with"]["translate"] == {"pipeline": "stub"}, j["passes_made_with"]
        # translated twice now: the first dub and this re-dub
        n = int(som.succeed("journalctl -u dubd -o cat | grep -c 'job 1: translate: done on the worker' || true").strip())
        assert n == 2, n
        assert len(api("jobs/1/markers")["markers"]) == nmark

    with subtest("browser: the Re-dub button and its panel (desktop and phone)"):
        som.succeed("${browserCheck} --job 1 --redub >&2")
        som.wait_until_succeeds(f"curl -sf {ok} {pub}/dub/api/jobs/1 | jq -e '.state == \"done\" and .generation == 4'", timeout=600)
        som.succeed("${browserCheck} --job 1 --redub --mobile >&2")
        som.wait_until_succeeds(f"curl -sf {ok} {pub}/dub/api/jobs/1 | jq -e '.state == \"done\" and .generation == 5'", timeout=600)
        vit.succeed("rm /run/systemd/system/dub-worker.service.d/recipe.conf && systemctl daemon-reload && systemctl restart dub-worker.service")

    with subtest("delete from the dashboard removes the files"):
        assert code(f"{dub} -X DELETE {pub}/dub/api/jobs/1") == "204"
        som.fail("test -e /var/lib/dubbing/jobs/1")

    with subtest("deleting a job mid-voice withdraws the worker's task; ids are not reused"):
        r = json.loads(som.succeed(f"curl -sf {dub} -X POST {pub}/dub/api/jobs -d '{{\"infohash\":\"${ih}\",\"content\":\"0\",\"lang\":\"de\"}}'"))
        assert r["id"] == 2, r
        som.wait_until_succeeds(f"curl -sf {ok} {pub}/dub/api/jobs/2 | jq -e '.stage == \"voice\" and (.tasks | to_entries | map(select(.value.state == \"leased\")) | length) > 0'", timeout=600)
        leased = [k for k, v in api("jobs/2")["tasks"].items() if v["state"] == "leased"]
        print("leased before delete:", leased)
        cursor = vit.succeed("journalctl -u dub-worker -n 0 --show-cursor -o cat | sed -n 's/^-- cursor: //p'").strip()
        assert code(f"{dub} -X DELETE {pub}/dub/api/jobs/2") == "204"
        vit.wait_until_succeeds(f"journalctl -u dub-worker --after-cursor='{cursor}' -o cat | grep -q 'withdrawn'", timeout=60)
        vit.wait_until_succeeds("[ -z \"$(ls -A /var/lib/dub-worker/tasks)\" ]", timeout=60)
        som.fail("test -e /var/lib/dubbing/jobs/2")

    with subtest("a clip job: one section, the file's German track as reference"):
        body = json.dumps({"infohash": "${ih}", "content": "0", "lang": "de", "title": "Test Film (2026).mkv",
                           "clip": {"start": 40, "end": 75}, "reference": {"lang": "de", "name": "German (official)"}})
        r = json.loads(som.succeed(f"curl -sf {dub} -X POST {pub}/dub/api/jobs -d '{body}'"))
        assert r["created"], r
        cj = r["id"]
        # the whole film in the same language is another job
        assert code(f"{dub} -X POST {pub}/dub/api/jobs -d '{{\"infohash\":\"${ih}\",\"content\":\"0\",\"lang\":\"de\",\"clip\":{{\"start\":1,\"end\":0.5}}}}'") == "400"
        assert code(f"{dub} -X POST {pub}/dub/api/jobs -d '{{\"infohash\":\"${ih}\",\"content\":\"0\",\"lang\":\"de\",\"reference\":{{\"lang\":\"de\",\"name\":\"a;b\"}}}}'") == "400"
        som.wait_until_succeeds(f"curl -sf {ok} {pub}/dub/api/jobs/{cj} | jq -e '.state == \"done\"'", timeout=600)
        j = api(f"jobs/{cj}")
        assert abs(j["duration"] - 35) < 0.5 and j["clip"] == {"start": 40, "end": 75} and j["reference"] == "German (official)", j
        m = som.succeed(f"curl -sf {ok} {pub}/dub/hls/{cj}/master.m3u8")
        assert 'NAME="German (official)",LANGUAGE="de"' in m and "ref.m3u8" in m, m
        for t in ["video", "orig", "dub", "ref"]:
            pl = som.succeed(f"curl -sf {ok} {pub}/dub/hls/{cj}/{t}.m3u8")
            total = sum(float(l[8:].split(",")[0]) for l in pl.splitlines() if l.startswith("#EXTINF:"))
            assert abs(total - 35) < 1.5, (t, total)
        pl = som.succeed(f"curl -sf {ok} {pub}/dub/hls/{cj}/ref.m3u8")
        init = pl.split('URI="')[1].split('"')[0].split("${host}")[1]
        seg = [l.split("${host}")[1] for l in pl.splitlines() if l.startswith("https://")][0]
        som.succeed(f"curl -sf {ok} {pub}{init} > /tmp/r.mp4 && curl -sf {ok} {pub}{seg} >> /tmp/r.mp4")
        assert som.succeed("ffprobe -v error -show_entries stream=codec_name -of csv=p=0 /tmp/r.mp4").strip() == "aac"
        # the video was re-encoded to H.264 and starts at the section's start
        v = som.succeed(f"curl -sf {ok} {pub}/dub/hls/{cj}/video.m3u8")
        assert "v-000.m4s" in v
        # the add-on's dub-only master has no reference, and a clip is no film stream
        assert code(f"{ph} {pub}/dub/addon/{atok}/hls/{cj}/dub-only/ref.m3u8") == "404"
        s = json.loads(som.succeed(f"curl -sf {ph} {pub}/dub/addon/{atok}/stream/series/tt2297757%3A1%3A1.json"))
        assert all(f"/hls/{cj}/" not in x["url"] for x in s["streams"]), s
        # markers on a clip: film time in, player time out
        mm = json.loads(som.succeed(f"curl -sf {dub} -X POST {pub}/dub/api/jobs/{cj}/markers -d '{{\"t\":50,\"type\":\"accent\"}}'"))
        assert mm["player_t"] == 10, mm
        som.succeed("${browserCheck} --job " + str(cj) + " --positions 12,24 --markers >&2")
        assert code(f"{dub} -X DELETE {pub}/dub/api/jobs/{cj}") == "204"

    with subtest("Webtor's film id holds only for the file it matched (movie_path)"):
        r = json.loads(som.succeed(f"curl -sf {dub} -X POST {pub}/dub/api/jobs -d '{{\"infohash\":\"${ih}\",\"content\":\"1\",\"lang\":\"es\",\"title\":\"CD2.mkv\",\"video_id\":\"tt0209144\",\"movie_path\":\"Film (2000)/Film.2000.mkv\"}}'"))
        som.wait_until_succeeds(f"curl -sf {ok} {pub}/dub/api/jobs/{r['id']} | jq -e '.link.state == \"unlinked\" and .video_id == null'", timeout=60)
        assert code(f"{dub} -X DELETE {pub}/dub/api/jobs/{r['id']}") == "204"
  '';
}
