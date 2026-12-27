# buildPebbleApp: turns a C face or app into a .pbw that is the same byte for
# byte on every build (../server/declared.py compares hashes). It runs the waf
# rules of the Pebble SDK's sdk-core with nixpkgs' arm-none-eabi gcc, without
# pebble-tool, which only wraps the same call and downloads at run time.
# Users: ./default.nix and ../../voice-gateway/pebble/package.nix.
#
# Not covered: apps with `enableMultiJS` (they need webpack 1) and Moddable
# ones. Take such an app's released .pbw with fetchurl.
{
  stdenvNoCC,
  fetchurl,
  gcc-arm-embedded,
  python3,
  nodejs,
}:
let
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
in
{
  # `file`: name of the .pbw in the output.
  buildPebbleApp =
    { file, ... }@args:
    stdenvNoCC.mkDerivation (
      {
        nativeBuildInputs = [
          gcc-arm-embedded
          python
          nodejs
        ];
        buildPhase = ''
          runHook preBuild
          export CC=arm-none-eabi-gcc AR=arm-none-eabi-ar NOCLIMB=1 PYTHONHASHSEED=0
          export SOURCE_DATE_EPOCH=315619200
          sdk=$TMPDIR/sdk/sdk-core/pebble
          mkdir $TMPDIR/sdk
          tar xzf ${sdkCore} -C $TMPDIR/sdk
          python3 $sdk/waf --version # unpacks its rules
          # Build times end up in the binaries and the manifest.
          substituteInPlace $sdk/common/tools/mkbundle.py $sdk/.waf3-*/waflib/extras/pebble_sdk_common.py \
            --replace-fail 'int(time.time())' 'int(os.environ["SOURCE_DATE_EPOCH"])'
          # pypng dropped the 8-bit alias; asRGBA is the same for 8-bit icons.
          substituteInPlace $sdk/common/tools/png2pblpng.py --replace-quiet 'asRGBA8()' 'asRGBA()'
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
      // removeAttrs args [ "file" ]
      // {
        passthru = {
          inherit sdkCore file;
        }
        // args.passthru or { };
      }
    );
}
