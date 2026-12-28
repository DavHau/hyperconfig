# buildPebbleApp: turns a C face or app into a .pbw that is the same byte for
# byte on every build (../server/declared.py compares hashes). It runs the waf
# rules of the Pebble SDK's sdk-core with nixpkgs' arm-none-eabi gcc
# (./toolchain.nix), without
# pebble-tool, which only wraps the same call and downloads at run time.
# Users: ./default.nix and ../../voice-gateway/pebble/package.nix.
#
# Not covered: apps with `enableMultiJS` (they need webpack 1) and Moddable
# ones. Take such an app's released .pbw with fetchurl.
{
  lib,
  stdenvNoCC,
  fetchurl,
  callPackage,
  python3,
  nodejs,
}:
let
  toolchain = callPackage ./toolchain.nix { };
  version = "4.44";
  # https://sdk.repebble.com/v1/files/sdk-core/4.44 names this URL.
  sdkCore = fetchurl {
    url = "https://sdk.repebble.com/releases/${version}/sdk-core.tar.gz";
    hash = "sha256-+c6YozXts6KxcqRDKXi7A/fUNIGKyHlBSGy447gAP9c=";
  };
  python = python3.withPackages (p: [
    p.freetype-py
    p.sh
    p.pypng
  ]);
  # Unpacked and ready to run from the store: ../../pebble-workshop compiles
  # with the same tree outside a nix build and gets the same bytes.
  sdk = stdenvNoCC.mkDerivation {
    pname = "pebble-sdk-core";
    inherit version;
    src = sdkCore;
    sourceRoot = "sdk-core/pebble";
    nativeBuildInputs = [ python ];
    dontConfigure = true;
    buildPhase = ''
      runHook preBuild
      python3 waf --version # unpacks its rules
      # Build times end up in the binaries and the manifest.
      substituteInPlace common/tools/mkbundle.py .waf3-*/waflib/extras/pebble_sdk_common.py \
        --replace-fail 'int(time.time())' 'int(os.environ["SOURCE_DATE_EPOCH"])'
      # pypng dropped the 8-bit alias; asRGBA is the same for 8-bit icons.
      substituteInPlace common/tools/png2pblpng.py --replace-quiet 'asRGBA8()' 'asRGBA()'
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      find . -name __pycache__ -prune -exec rm -r {} +
      mkdir $out
      cp -r . $out/
      runHook postInstall
    '';
    dontFixup = true;
  };
in
{
  inherit sdk python toolchain;
  # `file`: name of the .pbw in the output. `sdkMinor`: for an app that uses
  # calls of our own firmware; an older firmware then refuses to start it.
  buildPebbleApp =
    {
      file,
      sdkMinor ? null,
      ...
    }@args:
    stdenvNoCC.mkDerivation (
      {
        nativeBuildInputs = [
          toolchain
          python
          nodejs
        ];
        buildPhase = ''
          runHook preBuild
          # the build id covers the debug info: without the map it names the directory
          export CC="arm-none-eabi-gcc -ffile-prefix-map=$PWD=/app" AR=arm-none-eabi-ar NOCLIMB=1 PYTHONHASHSEED=0
          export SOURCE_DATE_EPOCH=315619200
          sdk=${sdk}
          ${lib.optionalString (sdkMinor != null) ''
            sdk=$TMPDIR/sdk
            cp -r --no-preserve=mode ${sdk} $sdk
            sed -i 's/^\(#define PROCESS_INFO_CURRENT_SDK_VERSION_MINOR\) .*/\1 ${toString sdkMinor}/' $sdk/emery/include/pebble_process_info.h
            # The way into the firmware's table, for calls libpebble.a doesn't know
            arm-none-eabi-objcopy --globalize-symbol=jump_to_pbl_function $sdk/emery/lib/libpebble.a
            grep -q 'SDK_VERSION_MINOR ${toString sdkMinor}$' $sdk/emery/include/pebble_process_info.h
          ''}
          python3 $sdk/waf configure build
          runHook postBuild
        '';
        installPhase = ''
          runHook preInstall
          mkdir -p $out
          python3 ${./normalize.py} build/*.pbw $out/${file}
          runHook postInstall
        '';
        dontFixup = true;
      }
      // removeAttrs args [
        "file"
        "sdkMinor"
      ]
      // {
        passthru = {
          inherit sdkCore file;
        }
        // args.passthru or { };
      }
    );
}
