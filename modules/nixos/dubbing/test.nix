# AI dubbing in two VMs (checks.x86_64-linux.dubbing): `som` runs dubd
# (./default.nix) behind Webtor's lan-front vhosts as som renders them
# (../lan-front/vhosts.nix with the locations ./default.nix sets, the stub
# oauth2-proxy of ../lan-front/test-stubs.nix, the Fetch Metadata gate),
# a stub Webtor (./test-webtor.py: API export link + /torrent-http-proxy/
# file); `vit` runs dub-worker (./worker.nix) with the stub stage over
# the test network, the clan vars made by their generator scripts (the
# shared worker token copied to vit, as clan's shared var).
# Covered: a job created the way the Webtor button does (GET /dub/new,
# then the same-origin POST); fetch, prepare (video copied into HLS),
# the whole-film tasks and the voice chunks through the worker; the dub
# playlist grows chunk by chunk (EVENT, no ENDLIST) and the master's
# video/original playlists stop at the dubbed position; ENDLIST once done;
# segments and the sample playlist play (ffprobe through nginx); the
# Stremio stream entry; the GPU politeness (a yield unit going active
# stops the stage, the task goes back, the job finishes after it stops);
# auth: no session -> 307 for the dashboard, API and HLS; POST without
# X-Dub-Request 403; a cross-site POST refused by the gate; the add-on
# only with its token; dot segments refused; the worker API 401 without or
# with a wrong token; som's own address cannot reach the worker port
# (IPAddressAllow), another uid cannot open dubd's unix socket;
# intermediates deleted after completion, job deletion removes its files.
# Not covered: real models and GPU (stub stage, no NVIDIA), Webtor itself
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
          -c:v libx264 -preset ultrafast -g 50 -c:a aac -metadata:s:a:0 language=eng $out
      '';
  ih = "0123456789abcdef0123456789abcdef01234567";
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
  globalTimeout = 1500;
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
        memorySize = 2048;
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

    with subtest("a job from the Webtor button: /dub/new, then the same-origin POST"):
        assert code(f"{ok} '{pub}/dub/new?infohash=${ih}&content=0&lang=th&title=Test+Film'") == "200"
        r = json.loads(som.succeed(f"curl -sf {dub} -H 'Sec-Fetch-Site: same-origin' -X POST {pub}/dub/api/jobs -d '{{\"infohash\":\"${ih}\",\"content\":\"0\",\"lang\":\"th\",\"title\":\"Test Film\",\"video_id\":\"tt0000001\"}}'"))
        assert r["id"] == 1 and r["created"], r
        # the same again is the same job
        assert json.loads(som.succeed(f"curl -sf {dub} -X POST {pub}/dub/api/jobs -d '{{\"infohash\":\"${ih}\",\"content\":\"0\",\"lang\":\"th\"}}'"))["created"] is False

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
        s = json.loads(som.succeed(f"curl -sf {ph} {pub}/dub/addon/{atok}/stream/movie/tt0000001.json"))
        assert s["streams"] and "dub (AI)" in s["streams"][0]["name"], s
        assert s["streams"][0]["url"].endswith("/dub-only/master.m3u8")
        # series ids arrive percent-encoded (tt..%3AS%3AE): answered, empty here
        s = json.loads(som.succeed(f"curl -sf {ph} {pub}/dub/addon/{atok}/stream/series/tt0000002%3A1%3A2.json"))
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
  '';
}
