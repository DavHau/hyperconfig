# packages.pebble-emulator: everything the watch tests run on, so that no
# script needs a firmware checkout's .venv. bin/pebble-emu is a headless
# Pebble Time 2 (platform emery) on upstream's QEMU, with the official
# firmware unless `run --images` names another; bin/python3 has libpebble2 and
# upstream's `pbl` and `pblconsole`, which speak the Pebble protocol to it;
# bin/pebble-phone and bin/pebble-face-shot do the phone's part with them.
# Keep it in infra-space, once per version:
#   infra-space-gcroot pin pebble-emulator $(nix build --no-link --print-out-paths .#pebble-emulator)
{
  stdenv,
  runCommand,
  fetchurl,
  fetchFromGitHub,
  fetchPypi,
  autoPatchelfHook,
  makeWrapper,
  python3,
  nodejs-slim,
  glib,
  pixman,
  zlib,
  SDL2,
  libpng,
  alsa-lib,
  libpulseaudio,
}:
let
  # the firmware the default images and the python libraries are from
  tag = "v4.48.3";
  sdkVersion = "0.1.21";

  image =
    name: hash:
    fetchurl {
      url = "https://github.com/coredevices/PebbleOS/releases/download/${tag}/qemu_emery_${tag}_${name}.bin";
      inherit hash;
    };
  images = runCommand "pebbleos-qemu-emery-${tag}" { } ''
    mkdir $out
    cp ${image "micro_flash" "sha256-TrlzA8PS1OiOgfVdL5TFNZccNT269jGfU9BBYhnDNYg="} $out/qemu_micro_flash.bin
    cp --sparse=always ${image "spi_flash" "sha256-jzUjGdPFS6L3a83BIEVtrYrl2kHhRHmAGe7ojW17phU="} $out/qemu_spi_flash.bin
  '';

  # Only the emulator out of the firmware SDK (the whole one is over a gigabyte).
  qemu = stdenv.mkDerivation {
    pname = "qemu-pebble";
    version = sdkVersion;
    src = fetchurl {
      url = "https://github.com/coredevices/PebbleOS-SDK/releases/download/v${sdkVersion}/pebbleos-sdk-${sdkVersion}-linux-x86_64.tar.gz";
      sha256 = "7563835f768855c72955c8d8de45af5cd674fee6859ef477a8d7c33fc674742b";
    };
    nativeBuildInputs = [ autoPatchelfHook ];
    buildInputs = [
      glib
      pixman
      zlib
      stdenv.cc.cc.lib
      SDL2
      libpng
      alsa-lib
      libpulseaudio
    ];
    # the SDK archive holds one archive per component
    unpackPhase = ''
      tar xzf $src --wildcards --strip-components=2 '*/components/qemu-pebble-*.tar.gz'
      mkdir qemu
      tar xzf qemu-pebble-*.tar.gz -C qemu
    '';
    dontConfigure = true;
    dontBuild = true;
    installPhase = ''
      runHook preInstall
      bin=$(find qemu -type f -path '*bin/qemu-pebble')
      mkdir -p $out
      cp -r "$(dirname "$(dirname "$bin")")"/. $out/
      chmod +x $out/bin/*
      runHook postInstall
    '';
    doInstallCheck = true;
    installCheckPhase = ''
      $out/bin/qemu-pebble -machine help | grep pebble-emery
    '';
  };

  pebbleos = fetchFromGitHub {
    owner = "coredevices";
    repo = "PebbleOS";
    inherit tag;
    sparseCheckout = [
      "tools/libs/pbl-cli"
      "tools/libs/pbl-console"
    ];
    hash = "sha256-Vn26E6uc08yLHRwovj+PTW2hFDUV1sVfUdRAwx4wQks=";
  };
  libraries =
    p:
    let
      pebbleosLib =
        pname: dir: dependencies:
        p.buildPythonPackage {
          inherit pname dependencies;
          version = "1.0.0";
          pyproject = true;
          src = "${pebbleos}/tools/libs/${dir}";
          build-system = [ p.setuptools ];
          doCheck = false; # its tests need the firmware tree
        };
      libpebble2 = p.buildPythonPackage rec {
        pname = "libpebble2";
        version = "0.0.38";
        pyproject = true;
        src = fetchPypi {
          inherit pname version;
          hash = "sha256-amNZarPIUEeKdfan1zhfNF4D1SXlXW8b3jtjpY4jILM=";
        };
        build-system = [ p.setuptools ];
        dependencies = [
          p.websocket-client
          p.pyserial
          p.six
        ];
        doCheck = false;
        pythonImportsCheck = [ "libpebble2.communication" ];
      };
    in
    [
      libpebble2
      (pebbleosLib "pbl" "pbl-cli" [ p.pyyaml ])
      (pebbleosLib "pbl-console" "pbl-console" [
        p.pyserial
        libpebble2
      ])
      p.pillow
    ];
  python = python3.withPackages libraries;
in
runCommand "pebble-emulator-${tag}"
  {
    nativeBuildInputs = [ makeWrapper ];
    passthru = {
      inherit qemu images python;
      # for ../../pebble-workshop/rig_phone.py
      phonePython = python3.withPackages (
        p:
        libraries p
        ++ [
          p.aiohttp
          p.cryptography
        ]
      );
    };
    meta.platforms = [ "x86_64-linux" ];
  }
  ''
    install -Dm644 -t $out/libexec ${./pebble-emu.py} ${./phone.py} ${./face-shot.py} ${./pkjs-host.js} ${./sample-weather.json}
    cd $out/libexec
    for f in *-*.*; do mv $f ''${f#*-}; done # without the hash of a store path
    cd - > /dev/null
    makeWrapper ${python}/bin/python3 $out/bin/pebble-emu \
      --add-flags $out/libexec/pebble-emu.py \
      --set-default PEBBLE_QEMU ${qemu}/bin/qemu-pebble \
      --set-default PEBBLE_EMU_IMAGES ${images}
    ln -s ${python}/bin/python3 $out/bin/python3
    ln -s python3 $out/bin/python
    # the phone's part, for tests without one: install, settings, a picture with sample data
    makeWrapper ${python}/bin/python3 $out/bin/pebble-phone --add-flags $out/libexec/phone.py
    makeWrapper ${python}/bin/python3 $out/bin/pebble-face-shot --add-flags $out/libexec/face-shot.py
    # runs a face's phone-side JavaScript
    ln -s ${nodejs-slim}/bin/node $out/bin/node
    $out/bin/python3 -c 'from pbl.emulator import connect_watch; import pblconsole.protocol, libpebble2.services.install'
  ''
