# packages.pebble-workshop: everything to build faces, apps and firmware for a
# Pebble Time 2, try them on an emulated watch, check a firmware bundle and put
# all of it on the real watch through `pebblectl` (../pebble-link). One command,
# ./workshop.py; its --help is the manual, ./skill what an agent reads.
# The same package serves infra-space and the spaces with
# `hyper.spaces.<name>.pebbleWorkshop.enable` (../spaces/pebble-workshop.nix).
#
# It compiles in the caller's session with the files that ../pebble-link/apps
# uses in a nix build, and gives the same bytes: no build on the host's
# nix-daemon, so the caller's memory and CPU limits hold. Only a firmware
# build fetches its compiler (4.6 GB, from PebbleOS' own flake) through nix.
{
  lib,
  stdenvNoCC,
  callPackage,
  fetchurl,
  makeWrapper,
  python3,
  nix,
  nodejs-slim,
  bash,
  coreutils,
  git,
  pebble-apps,
  pebble-emulator,
}:
let
  inherit (callPackage ../pebble-link/apps/buildPebbleApp.nix { }) sdk python toolchain;

  # The maker's current release: the firmware the emulated watch runs and the
  # bundle `firmware official` gives. Moved by hand to a newer one, with the
  # digests of its GitHub release and a run of ./test.nix.
  tag = "v4.48.4";
  board = "obelix_pvt"; # Pebble Time 2
  asset =
    name: sha256:
    fetchurl {
      url = "https://github.com/coredevices/PebbleOS/releases/download/${tag}/${name}";
      inherit sha256;
    };
  images = stdenvNoCC.mkDerivation {
    name = "pebbleos-qemu-emery-${tag}";
    dontUnpack = true;
    installPhase = ''
      mkdir $out
      cp ${asset "qemu_emery_${tag}_micro_flash.bin" "8cf38718e1d9bd2075fdc70c99bbc5b21f40f24f4b8d442d126f95267cea0609"} $out/qemu_micro_flash.bin
      cp --sparse=always ${asset "qemu_emery_${tag}_spi_flash.bin" "8f352319d3c54ba2f76bcdc120456dad8ae5da41e144798019eee88d6d7ba615"} $out/qemu_spi_flash.bin
    '';
    dontFixup = true;
  };
  bundle = asset "normal_${board}_${tag}.pbz" "51518c0920198dac877eee35aca93993be97f2b2bbcc91eae72dd103a8c47962";

  # Not the TV remotes: they need ../tv-remote on the host, one a token, one our firmware.
  ready = lib.filterAttrs (n: p: lib.isDerivation p && !lib.hasPrefix "tv-" n) pebble-apps;
in
stdenvNoCC.mkDerivation {
  name = "pebble-workshop";
  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./workshop.py
      ./gate.py
      ./test_workshop.py
      ./firmware-build.sh
      ./firmware-patches
      ./template
      ./skill
    ];
  };
  nativeBuildInputs = [
    makeWrapper
    python3
  ];
  firmware = builtins.toJSON { inherit tag board bundle; };
  passAsFile = [ "firmware" ];
  installPhase = ''
    runHook preInstall
    share=$out/share/pebble-workshop
    mkdir -p $share/{apps,sources} $out/libexec
    cp workshop.py gate.py $out/libexec/
    cp -r template skill firmware-patches firmware-build.sh $share/
    cp ${../pebble-link/apps/normalize.py} $share/normalize.py
    cp $firmwarePath $share/firmware.json
    cp -r ${../pebble-link/apps/ahead} $share/sources/ahead
    ${lib.concatStrings (lib.mapAttrsToList (n: p: "ln -s ${p} $share/apps/${n}\n") ready)}
    # nix, pebblectl and an ssh-less environment come from the caller
    makeWrapper ${python3}/bin/python3 $out/bin/pebble-workshop \
      --add-flags $out/libexec/workshop.py \
      --prefix PATH : ${
        lib.makeBinPath [
          pebble-emulator
          git
          bash
          coreutils
        ]
      } \
      --set-default PEBBLE_EMU_IMAGES ${images} \
      --set WORKSHOP_SHARE $share \
      --set WORKSHOP_SDK ${sdk} \
      --set WORKSHOP_PYTHON ${python}/bin/python3 \
      --set WORKSHOP_PATH ${
        lib.makeBinPath [
          toolchain
          python
          nodejs-slim
          bash
          coreutils
        ]
      }
    runHook postInstall
  '';
  doInstallCheck = true;
  nativeInstallCheckInputs = [ nix ];
  installCheckPhase = ''
    runHook preInstallCheck
    export HOME=$TMPDIR/home NIX_STATE_DIR=$TMPDIR/nix OFFICIAL=${bundle} AHEAD=${pebble-apps.ahead}/ahead.pbw WORKSHOP=$out
    python3 test_workshop.py
    runHook postInstallCheck
  '';
  passthru = { inherit images tag; };
  meta.platforms = [ "x86_64-linux" ];
}
