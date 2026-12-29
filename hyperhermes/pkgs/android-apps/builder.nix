# The gradle + androidenv + mitm-cache APK builder shared by ./default.nix
# (the Hermes phone apps) and hyperconfig's own apps (e.g. Voice Unlock,
# modules/nixos/voice-gateway/android): one SDK, one recipe. The APK comes
# out UNSIGNED and zip-aligned; ../../modules/android-apps.nix signs it.
#
# app { pname; version; src; patches ? [ ]; jdks; task; apkGlob; deps;
#       extraGradleFlags ? [ ]; native ? false; extraPlatforms ? [ ];
#       postPatch ? ""; }
# native: the app compiles C/C++ (adds the NDK and CMake to the SDK).
# extraPlatforms: SDK platforms it compiles against besides the common ones.
# Keep additions conditional: an app whose derivation changes is rebuilt,
# and its lock may name Google index files that have moved on since.
{
  lib,
  stdenv,
  gradle_9,
  jdk21_headless,
  androidenv,
  git,
  which,
  mitm-cache,
  openssl,
  curl,
  cacert,
  python3,
  util-linux,
  iproute2,
  writeShellScript,
  path,
}:
let
  mkSdk =
    native: extraPlatforms:
    (androidenv.composeAndroidPackages ({
      platformToolsVersion = "37.0.1";
      buildToolsVersions = [
        "36.0.0"
        "37.0.0"
      ];
      platformVersions = [
        "36"
        "37.0"
        # Hermes Mobile >= 3.7 compiles against the minor platform 37.1.
        "37.1"
      ]
      ++ extraPlatforms;
      includeEmulator = false;
      includeSystemImages = false;
      includeNDK = native;
    }
    // lib.optionalAttrs native {
      ndkVersions = [ "28.2.13676358" ];
      cmakeVersions = [ "3.22.1" ];
    })).androidsdk;
  homeOf = sdk: "${sdk}/libexec/android-sdk";
  sdk = mkSdk false [ ];

  # passthru.recordedDeps: the app's lock file, recorded INSIDE the Nix sandbox.
  # nixpkgs' mitmCache.updateScript runs the app's own gradle build as the user
  # who calls it (without bwrap: with their whole home), which is no way to treat
  # a source we don't trust. Here the build runs in a fixed-output derivation, in
  # a network namespace that reaches only the addresses of `mavenHosts`, port 443
  # (./record-deps.py; other sites on the same CDN addresses stay reachable. It also
  # needs a loopback of its own, som refuses builds the host's). The hash is a
  # placeholder: nix names the real one and keeps the file (./README.md, Updating).
  mavenHosts = [
    "dl.google.com"
    "repo.maven.apache.org"
    "plugins.gradle.org"
    "plugins-artifacts.gradle.org"
    "packages.jetbrains.team"
  ];
  gradleTools = "${path}/pkgs/development/tools/build-managers/gradle";
  # In the namespace: names for the hosts, the recorder (its flags are nixpkgs',
  # update-deps.nix), then the command.
  recordInside = writeShellScript "record-deps-inside" ''
    set -euo pipefail
    ip link set lo up
    python3 ${./record-deps.py} inside "$netSocket" ${toString mavenHosts} > "$MITM_CACHE_CERT_DIR/hosts" &
    net=$!
    for _ in {1..50}; do [ -s "$MITM_CACHE_CERT_DIR/hosts" ] && break; sleep 0.2; done
    mount --bind "$MITM_CACHE_CERT_DIR/hosts" /etc/hosts
    (cd "$MITM_CACHE_CERT_DIR" && SSL_CERT_FILE=${cacert}/etc/ssl/certs/ca-bundle.crt exec mitm-cache \
      -l"$MITM_CACHE_ADDRESS" record --reject '\.(md5|sha(1|256|512:?):?)$' \
      --forget-redirects-from '.*' --record-text '/maven-metadata\.xml$' > /dev/null 2>&1) &
    mitm=$!
    for _ in {1..50}; do curl -so /dev/null "$MITM_CACHE_ADDRESS" && break; sleep 0.2; done
    "$@"
    kill -INT "$mitm"
    wait "$mitm" || true
    kill "$net"
  '';
  recordDeps =
    pkg:
    pkg.overrideAttrs (old: {
      name = "${old.pname}-recorded-deps.json";
      mitmCache = "";
      gradleInitScript = "${gradleTools}/init-deps.gradle";
      nativeBuildInputs = old.nativeBuildInputs ++ [
        mitm-cache
        openssl
        curl
        python3
        util-linux
        iproute2
      ];
      # Before gradle's configure hook, which reads MITM_CACHE_*.
      postPatch =
        (old.postPatch or "")
        + "\n"
        + ''
          export MITM_CACHE_CERT_DIR=$(mktemp -d) MITM_CACHE_HOST=127.0.0.1 MITM_CACHE_PORT=8118
          export MITM_CACHE_ADDRESS=$MITM_CACHE_HOST:$MITM_CACHE_PORT MITM_CACHE_CA=$MITM_CACHE_CERT_DIR/ca.cer
          openssl genrsa -out "$MITM_CACHE_CERT_DIR/ca.key" 2048
          openssl req -x509 -new -nodes -key "$MITM_CACHE_CERT_DIR/ca.key" -sha256 -days 1 -out "$MITM_CACHE_CA" -subj "/CN=example.org"
        '';
      buildPhase = ''
        runHook preBuild
        flags=()
        concatTo flags gradleFlags gradleFlagsArray
        export netSocket="$NIX_BUILD_TOP/net"
        python3 ${./record-deps.py} outside "$netSocket" ${toString mavenHosts} &
        unshare --user --map-root-user --net --mount ${recordInside} gradle "''${flags[@]}" --parallel "$gradleUpdateTask"
      '';
      installPhase = ''
        python3 ${gradleTools}/compress-deps-json.py "$MITM_CACHE_CERT_DIR/out.json" "$out"
      '';
      outputHashMode = "flat";
      outputHashAlgo = "sha256";
      outputHash = lib.fakeHash;
    });

  app =
    {
      pname,
      version,
      src,
      patches ? [ ],
      jdks,
      task,
      apkGlob,
      deps,
      extraGradleFlags ? [ ],
      native ? false,
      extraPlatforms ? [ ],
      postPatch ? "",
    }:
    let
      androidHome = homeOf (mkSdk native extraPlatforms);
    in
    stdenv.mkDerivation (finalAttrs: lib.optionalAttrs (postPatch != "") { inherit postPatch; } // {
      inherit
        pname
        version
        src
        patches
        ;
      nativeBuildInputs = [
        gradle_9
        jdk21_headless
        git
      ]
      ++ lib.optional native which;
      mitmCache = gradle_9.fetchDeps {
        pkg = finalAttrs.finalPackage;
        data = deps;
      };
      # Gradle runs on JDK 21; the app's toolchain (17 or 21) comes from the
      # store, never from foojay's downloader.
      env = {
        JAVA_HOME = jdk21_headless.home;
        ANDROID_HOME = androidHome;
        ANDROID_SDK_ROOT = androidHome;
      };
      gradleFlags = [
        "-Dorg.gradle.java.installations.auto-download=false"
        "-Dorg.gradle.java.installations.auto-detect=false"
        "-Dorg.gradle.java.installations.paths=${lib.concatMapStringsSep "," (j: j.home) jdks}"
        "-Dorg.gradle.configuration-cache=false"
        "-Dorg.gradle.caching=false"
        # The SDK's own aapt2: the one in Maven is a dynamically linked
        # binary for FHS systems.
        "-Pandroid.aapt2FromMavenOverride=${androidHome}/build-tools/37.0.0/aapt2"
      ]
      ++ extraGradleFlags;
      gradleBuildTask = task;
      # Recording the deps runs the real build: the generic nixDownloadDeps
      # resolves every configuration, which AGP's variants refuse.
      gradleUpdateTask = task;
      # Hermes Mobile asks git for the commit it embeds (GIT_SHA).
      preBuild = ''
        git init -q && git -c user.email=b@b -c user.name=b commit -q --allow-empty -m build
      '';
      installPhase = ''
        runHook preInstall
        mkdir -p $out
        apk=$(echo ${apkGlob})
        ${androidHome}/build-tools/37.0.0/zipalign -c -P 16 4 "$apk"
        cp "$apk" $out/${pname}-${version}-unsigned.apk
        runHook postInstall
      '';
      dontFixup = true;
      passthru.apk = "${pname}-${version}-unsigned.apk";
      passthru.recordedDeps = recordDeps finalAttrs.finalPackage;
      passthru.buildTools = "${androidHome}/build-tools/37.0.0";
      meta.platforms = [ "x86_64-linux" ];
    });
in
{
  inherit app sdk;
  androidHome = homeOf sdk;
}
