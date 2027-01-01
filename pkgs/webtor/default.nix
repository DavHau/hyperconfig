# Webtor's services (github.com/webtor-io/*, Go, MIT) built from source, for
# the native Webtor (../../modules/nixos/webtor/native.nix). Each component
# is built from the commit the pinned all-in-one image
# ghcr.io/webtor-io/self-hosted (pin `webtor`, ../../modules/nixos/webtor)
# carries: the `org.opencontainers.image.revision` label of the component
# image its Dockerfile names (./sources.json: rev, source hash, vendorHash;
# pins.json `webtor-native`, frozen: it moves with that image). Upstream's
# Dockerfiles build static (CGO off, `-s -w`) binaries named `server`; here
# each binary carries its component's name. web-ui is
# ../../modules/nixos/webtor/web-ui.nix (the image's commit plus our add-on
# resolve patch) with the files it reads relative to its working directory
# (templates, pub, migrations, locales, the webpack assets) next to it.
# nginx-vod is nginx with Kaltura's vod and secure-token modules at the
# commits webtor-io's nginx-vod image pins (from webtor-io's mirrors).
# `config` holds self-hosted's own files (torrent-http-proxy's route table,
# the inner nginx template, the crontab) at the image's commit.
{
  lib,
  buildGoModule,
  buildNpmPackage,
  fetchFromGitHub,
  nginx,
  nginxModules,
  openssl,
  callPackage,
  postgresql,
  runCommand,
  makeWrapper,
  ffmpeg-headless,
  glibc,
}:
let
  sources = lib.importJSON ./sources.json;
  # two protobuf packages register the same file (upstream's ldflags; a -X
  # for a symbol a binary does not link is ignored)
  ldflags = [
    "-s"
    "-w"
    "-X google.golang.org/protobuf/reflect/protoregistry.conflictPolicy=ignore"
  ];
  component =
    name:
    {
      subPackage ? ".",
      cgo ? false,
      extra ? { },
    }:
    let
      s = sources.${name};
    in
    buildGoModule (
      {
        pname = "webtor-${name}";
        version = "0-unstable-${builtins.substring 0 8 s.rev}";
        src = fetchFromGitHub {
          owner = "webtor-io";
          repo = name;
          inherit (s) rev hash;
        };
        inherit (s) vendorHash;
        inherit ldflags;
        env.CGO_ENABLED = if cgo then 1 else 0;
        subPackages = [ subPackage ];
        # Upstream's tests need postgres, redis, S3 or the network.
        doCheck = false;
        postInstall = ''
          for f in $out/bin/*; do
            [ "$(basename "$f")" = ${lib.escapeShellArg name} ] || mv "$f" $out/bin/${lib.escapeShellArg name}
          done
        '';
        passthru = { inherit (s) rev; };
        meta = {
          description = "Webtor ${name}";
          homepage = "https://github.com/webtor-io/${name}";
          license = lib.licenses.mit;
          mainProgram = name;
          platforms = lib.platforms.linux;
        };
      }
      // extra
    );

  webUiBin = callPackage ../../modules/nixos/webtor/web-ui.nix { };
  webUiSrc = webUiBin.src;

  # web-ui's webpack bundle (assets/dist), what upstream's node stage builds.
  webUiAssets = buildNpmPackage {
    pname = "webtor-web-ui-assets";
    inherit (webUiBin) version;
    src = webUiSrc;
    # the web-ui build's patches (Discover's JS and the locales:
    # web-ui-discover.patch). Its JS tests are `passthru.tests.npm`
    # (checks.webtor-web-ui-js), not this build's check: som deploys this
    # derivation, and a change to a test should not rebuild it.
    inherit (webUiBin) patches;
    npmDepsHash = "sha256-nBUnElng7lREW3KcSfwU9eI6jvraNf+WXse9FKRAyhQ=";
    npmBuildScript = "build";
    installPhase = ''
      runHook preInstall
      cp -r assets/dist $out
      runHook postInstall
    '';
  };

  config = fetchFromGitHub {
    owner = "webtor-io";
    repo = "self-hosted";
    # tag v2.2.4, the image's revision label
    rev = "c49a71f3c569decb7f0806dab3ba5f3c4e981f8a";
    hash = "sha256-7JlS2Ok2OaOYE25f/WsoqPwfB0xYF0iYQwBlHI4KAyI=";
  };
in
lib.recurseIntoAttrs rec {
  rest-api = component "rest-api" { };
  torrent-store = component "torrent-store" { };
  magnet2torrent = component "magnet2torrent" { subPackage = "server"; };
  # go-libutp (uTP) is C: the one cgo component (upstream links it static)
  # ./torrent-web-seeder-listen-port.patch: TORRENT_CLIENT_LISTEN_PORT sets
  # the peer listen port (upstream: always the library's 42069), for a port
  # a VPN forwards (../../modules/nixos/mullvad-egress/portforward.nix).
  # ./torrent-web-seeder-viewer-first.patch: while anyone streams a torrent,
  # Vault's own read of it (X-Role vault) gets only VAULT_YIELD_READAHEAD
  # (16MB) of window instead of MAX_READAHEAD, so a viewer who seeks past
  # Vault's position is not starved by the save (anacrolix serves equal
  # readahead windows lowest piece index first).
  torrent-web-seeder = component "torrent-web-seeder" {
    subPackage = "server";
    cgo = true;
    extra.patches = [
      ./torrent-web-seeder-listen-port.patch
      ./torrent-web-seeder-viewer-first.patch
    ];
  };
  # The same, linked static like upstream's image build (CGO_LDFLAGS
  # -static on glibc), to be mounted over the all-in-one image's binary
  # (alpine: no glibc to load a dynamic one).
  torrent-web-seeder-static = torrent-web-seeder.overrideAttrs (old: {
    pname = "webtor-torrent-web-seeder-static";
    buildInputs = (old.buildInputs or [ ]) ++ [ glibc.static ];
    env = old.env // {
      CGO_LDFLAGS = "-static";
    };
  });
  torrent-web-seeder-cleaner = component "torrent-web-seeder-cleaner" { };
  torrent-http-proxy = component "torrent-http-proxy" { };
  torrent-archiver = component "torrent-archiver" { };
  srt2vtt = component "srt2vtt" { };
  external-proxy = component "external-proxy" { };
  video-info = component "video-info" { };
  subtitle-translate = component "subtitle-translate" { };
  # shells out to ffmpeg/ffprobe (PATH lookup); `player` is its HTML player.
  # ./content-transcoder-vaapi-1080p.patch: MAX_TRANSCODE_HEIGHT (a video
  # over 1080p is encoded down instead of refused) and VAAPI_DEVICE (the
  # encode on the GPU, software after a failed GPU run); both off unless
  # set. Its tests run here against real FFmpeg: a 2160p HEVC Main10 PQ
  # sample is probed (-data_dump_format: FFmpeg 7+), passed through to a
  # browser declaring UHD HEVC, encoded to 1080p H.264 for one that does
  # not; the GPU tests skip without a render node (VAAPI_TEST_DEVICE).
  # Upstream's TestGolden_* are left out: they fail on this builder with
  # and without the patch (a segment Content-Type from the build host's
  # mime table).
  content-transcoder = component "content-transcoder" {
    extra = {
      patches = [ ./content-transcoder-vaapi-1080p.patch ];
      nativeBuildInputs = [ makeWrapper ];
      doCheck = true;
      nativeCheckInputs = [ ffmpeg-headless ];
      checkPhase = ''
        runHook preCheck
        UHD_REAL_FFMPEG=1 go test github.com/webtor-io/content-transcoder/services -run 'TestMaxHeight|TestVAAPI|TestUsableVAAPI|TestUHD_RealFFmpeg|TestLegacyPlaylist_Unsupported|TestSessionPlaylist_Unsupported|TestSourceProbe|TestSourceProber|TestParseSourceProbe|TestVideoRoute|TestNormalizeH264|TestInputsRefusePlaylists' -v
        runHook postCheck
      '';
      postFixup = ''
        wrapProgram $out/bin/content-transcoder --prefix PATH : ${lib.makeBinPath [ ffmpeg-headless ]}
        mkdir -p $out/share/content-transcoder
        cp -r $src/player $out/share/content-transcoder/player
      '';
    };
  };
  content-prober = component "content-prober" {
    subPackage = "server";
    extra = {
      nativeBuildInputs = [ makeWrapper ];
      postFixup = ''
        wrapProgram $out/bin/content-prober --prefix PATH : ${lib.makeBinPath [ ffmpeg-headless ]}
      '';
    };
  };
  # reads its migrations directory relative to its working directory: share/vault
  # ./vault-partial.patch (services/partial.go): upstream stores a torrent's
  # files in order and fails the whole run at the first one it cannot read, so
  # one file with pieces nobody has kept all others out (a 52-file pack
  # stored nothing, 2027-01-01). Now a file whose pieces the seeder reports as
  # on no peer for 5 min, while its download stands still (or that receives
  # nothing for 20) is set aside, every
  # other file is stored, and the run is repeated after 30 min, growing to 2 h
  # while nothing new comes. Until all files are there the resource stays
  # `store_error`, upstream's own "not whole, retried": stored files are served
  # one by one, nothing takes it for complete. The counts are in a table of
  # their own, resource_partial (no numbered migration: upstream's next one
  # would be skipped), and in GET /resource/<id> as `partial`. A piece shared
  # with a file that is not stored is checked with that file's bytes from the
  # torrent. A stored file is uploaded anew only when the store takes writes
  # and still does not have it. Static (CGO off): ./../../modules/nixos/webtor
  # mounts it over the image's. Its Go tests: checks.webtor-vault-go.
  vault = component "vault" {
    extra = {
      patches = [ ./vault-partial.patch ];
      postFixup = ''
        mkdir -p $out/share/vault
        cp -r $src/migrations $out/share/vault/migrations
      '';
      passthru = {
        inherit (sources.vault) rev;
        # upstream's tests and ours, with a fake torrent and S3 and a real
        # postgres; not this build's check, som deploys this derivation
        tests.go = vault.overrideAttrs (old: {
          pname = "webtor-vault-tests";
          nativeBuildInputs = old.nativeBuildInputs ++ [ postgresql ];
          doCheck = true;
          checkPhase = ''
            runHook preCheck
            initdb -D $TMPDIR/db -U postgres --auth=trust -E UTF8 --locale=C >/dev/null
            pg_ctl -D $TMPDIR/db -w -o "-p 55432 -k $TMPDIR -c listen_addresses=127.0.0.1 -c fsync=off" -l $TMPDIR/db.log start
            VAULT_TEST_PG_DSN='postgres://postgres:x@127.0.0.1:55432/postgres?sslmode=disable' \
              go test -ldflags=-X=google.golang.org/protobuf/reflect/protoregistry.conflictPolicy=ignore github.com/webtor-io/vault/services -count=1 -v | tee $TMPDIR/out
            pg_ctl -D $TMPDIR/db -m immediate stop
            # without the database they would only be skipped
            grep -q -- '--- PASS: TestPartial_FirstFileIncomplete' $TMPDIR/out
            runHook postCheck
          '';
        });
      };
    };
  };

  # web-ui's working directory: the binary and what it reads relative to it
  # (the unit's WorkingDirectory is share/web-ui).
  web-ui = runCommand "webtor-web-ui-app-${webUiBin.version}" {
    nativeBuildInputs = [ makeWrapper ];
    # not `bin`: lib.getExe (via getBin) would pick that output and run the
    # binary without the ffmpeg PATH wrapper
    passthru = {
      unwrapped = webUiBin;
      assets = webUiAssets;
      # the patched tree's JS tests (package.json's `npm test`), checks.webtor-web-ui-js
      tests.npm = webUiAssets.overrideAttrs (old: {
        pname = "webtor-web-ui-js-tests";
        # Test files only, so here and not in web-ui.nix's `patches`: what is
        # shipped stays the same derivation. Upstream's tests slept a fixed
        # 5 to 50 ms and expected every other timer to have fired by then,
        # which a busy builder does not keep. Now time is simulated
        # (assets/src/js/test/time.mjs), and real work is waited for.
        patches = old.patches ++ [ ../../modules/nixos/webtor/web-ui-js-tests.patch ];
        doCheck = true;
        checkPhase = ''
          runHook preCheck
          npm test
          runHook postCheck
        '';
      });
    };
    meta.mainProgram = "web-ui";
  } ''
    d=$out/share/web-ui
    mkdir -p $d/assets $out/bin
    # templates: upstream's with the "Dub (AI)" form (web-ui.nix `templates`)
    cp -r ${webUiBin.templates} $d/templates
    cp -r ${webUiSrc}/pub ${webUiSrc}/migrations $d/
    ln -s ${webUiAssets} $d/assets/dist
    # ffmpeg: the thumbnail fallback (services/thumbnail)
    makeWrapper ${lib.getExe webUiBin} $out/bin/web-ui --prefix PATH : ${lib.makeBinPath [ ffmpeg-headless ]}
    ln -s $out/bin/web-ui $d/web-ui
  '';

  # nixpkgs' vod (dio-az's fork) and secure-token module definitions with
  # the sources swapped for the commits webtor-io's nginx-vod image pins.
  nginx-vod =
    (nginx.override {
      modules = [
        (nginxModules.vod.overrideAttrs {
          version = "0-unstable-2024-03-18";
          src = fetchFromGitHub {
            owner = "webtor-io";
            repo = "nginx-vod-module";
            rev = "26f06877b0f2a2336e59cda93a3de18d7b23a3e2";
            hash = "sha256-D+l9SNri/+5kfHFkOwwkhc9EaF56EZGyIq3WniuOfE8=";
          };
          # nixpkgs raises MAX_CLIPS; the image keeps upstream's
          postPatch = "";
          # as the image: no ffmpeg/libxml2 (its build stage has neither
          # -dev package), so no audio filtering, thumbnails or DFXP; the
          # old module does not build against ffmpeg 8+ anyway
          buildInputs = [ openssl ];
        })
        (nginxModules.secure-token.overrideAttrs {
          version = "0-unstable-2024-03-03";
          src = fetchFromGitHub {
            owner = "webtor-io";
            repo = "nginx-secure-token-module";
            rev = "24f7b99d9b665e11c92e585d6645ed6f45f7d310";
            hash = "sha256-wDBGp9h80XRU6FYNDxRGEV7NAsJHiNW8Iph7tcRRivk=";
          };
        })
      ];
    }).overrideAttrs
      (o: {
        pname = "webtor-nginx-vod";
        # gcc 15's C23 default breaks the vod module's `void f()` exit
        # handlers (upstream's image builds with -std=gnu17 as well); nginx
        # here has libxml2 (xslt), so its DFXP subtitles build, against a
        # libxml2 that deprecates `recovery`
        env = (o.env or { }) // {
          NIX_CFLAGS_COMPILE = toString (o.env.NIX_CFLAGS_COMPILE or "") + " -std=gnu17 -Wno-error=deprecated-declarations";
        };
      });

  inherit config;
}
