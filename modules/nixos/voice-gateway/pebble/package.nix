# The Voice Unlock watchapp (.pbw) for the Pebble Time 2 (emery; basalt and
# diorite too), built with the Core Devices Pebble SDK's sdk-core (its waf
# build rules, headers, libpebble.a) and nixpkgs' arm-none-eabi gcc, no
# pebble-tool (it only wraps the same waf call and downloads at runtime).
# Wired as packages.voice-unlock-pbw (../../../flake-parts/voice-unlock.nix);
# edi serves it at https://voice.davhau.com/pebble/voice-unlock.pbw.
#
# demo = true builds the screenshot variant (a sample code on start, no
# phone needed) for ./test-emulator.sh.
{
  lib,
  stdenvNoCC,
  fetchurl,
  gcc-arm-embedded,
  python3,
  nodejs,
  demo ? false,
}:
let
  sdkVersion = "4.44";
  # https://sdk.repebble.com/v1/files/sdk-core/4.44 names this URL.
  sdkCore = fetchurl {
    url = "https://sdk.repebble.com/releases/${sdkVersion}/sdk-core.tar.gz";
    hash = "sha256-+c6YozXts6KxcqRDKXi7A/fUNIGKyHlBSGy447gAP9c=";
  };
  py = python3.withPackages (ps: [
    ps.freetype-py
    ps.sh
    ps.pypng
  ]);
in
stdenvNoCC.mkDerivation {
  pname = "voice-unlock-pbw" + lib.optionalString demo "-demo";
  version = "1.0.0";
  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./src
      ./package.json
      ./wscript
    ];
  };
  nativeBuildInputs = [
    gcc-arm-embedded
    py
    nodejs
  ];
  passthru = { inherit sdkCore sdkVersion; };
  buildPhase = ''
    runHook preBuild
    mkdir -p "$TMPDIR/sdk"
    tar xzf ${sdkCore} -C "$TMPDIR/sdk"
    patchShebangs "$TMPDIR/sdk/sdk-core/pebble/waf"
    export CC=arm-none-eabi-gcc AR=arm-none-eabi-ar NOCLIMB=1
    ${lib.optionalString demo ''export CFLAGS="-DVOICE_UNLOCK_DEMO"''}
    python3 "$TMPDIR/sdk/sdk-core/pebble/waf" configure build
    runHook postBuild
  '';
  installPhase = ''
    runHook preInstall
    mkdir -p $out
    cp build/*.pbw $out/voice-unlock.pbw
    runHook postInstall
  '';
}
