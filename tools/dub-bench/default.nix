# dub-bench (./README.md): the real dubbing stages on a reference section
# outside dubd, and the per-line audit of the result (missing voices,
# tone and accent jumps, who speaks when, timing) calibrated on an
# official dub, with fault injection and the comparison with Dave's marks.
#
# The audit's Python is the dubbing stage's own "front" environment
# (../../pkgs/dub-stages: torch-bin with sm_120, transformers 5.27.1) plus
# SpeechBrain and Silero VAD; Piper (English/German voices) for the accent
# faults; espeak-ng (German phonemes of a line's text) for the accent judge
# (./dub_bench/accent.py, model ./dub_bench/accent_model.json). `run` calls the packaged `dub-stage`
# (or --stage). checkPhase runs ./tests (synthetic audio, no model).
{
  lib,
  pkgs,
  stdenvNoCC,
  makeWrapper,
  ffmpeg-headless,
  piper-tts,
  espeak-ng,
  util-linux,
  dejavu_fonts,
}:
let
  # the stage's package set: unfree CUDA torch-bin, as modules/nixos/dubbing/worker.nix builds it
  gpuPkgs = import pkgs.path {
    inherit (pkgs.stdenv.hostPlatform) system;
    inherit (pkgs) overlays;
    config = pkgs.config // {
      allowUnfree = true;
      cudaCapabilities = [ "12.0" ];
    };
  };
  dubStages = gpuPkgs.callPackage ../../pkgs/dub-stages { };
  dubbing = pkgs.callPackage ../../pkgs/dubbing { };
  py = dubStages.passthru.frontEnv.python.withPackages (
    ps: with ps; [
      huggingface-hub
      librosa
      numpy
      scikit-learn
      soundfile
      speechbrain
      silero-vad
      torch
      torchaudio
      transformers
    ]
  );
  # the unit tests need numpy + soundfile (+ espeak-ng for the accent judge's phonemiser)
  testPy = pkgs.python3.withPackages (ps: [
    ps.numpy
    ps.soundfile
  ]);
in
stdenvNoCC.mkDerivation {
  pname = "dub-bench";
  version = "0.1.0";
  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./dub_bench
      ./tests
    ];
  };
  nativeBuildInputs = [ makeWrapper ];
  nativeCheckInputs = [
    testPy
    espeak-ng
  ];
  doCheck = true;
  dontConfigure = true;
  dontBuild = true;
  checkPhase = ''
    runHook preCheck
    DUB_BENCH_ESPEAK=${lib.getExe espeak-ng} PYTHONPATH=$PWD python3 -m unittest discover -s tests -v
    runHook postCheck
  '';
  installPhase = ''
    runHook preInstall
    mkdir -p $out/lib/dub-bench $out/bin
    cp -r dub_bench $out/lib/dub-bench/
    makeWrapper ${py}/bin/python3 $out/bin/dub-bench \
      --add-flags "-m dub_bench.cli" \
      --set PYTHONPATH $out/lib/dub-bench:${dubbing}/lib/dubbing:${dubStages}/lib/dub-stages \
      --set-default DUB_BENCH_STAGE ${dubStages}/bin/dub-stage \
      --set-default DUB_FFMPEG ${lib.getExe' ffmpeg-headless "ffmpeg"} \
      --set-default DUB_BENCH_PIPER ${lib.getExe piper-tts} \
      --set-default DUB_BENCH_ESPEAK ${lib.getExe espeak-ng} \
      --set-default DUB_BENCH_FONT ${dejavu_fonts}/share/fonts/truetype/DejaVuSans.ttf \
      --set-default TRITON_LIBCUDA_PATH /run/opengl-driver/lib \
      --set USE_HUB_KERNELS 0 \
      --set HF_HUB_DISABLE_TELEMETRY 1 \
      --set PYTHONDONTWRITEBYTECODE 1 \
      --prefix PATH : ${
        lib.makeBinPath [
          ffmpeg-headless
          util-linux
        ]
      }
    runHook postInstall
  '';
  passthru = { inherit dubStages; };
  meta = {
    description = "Reference-scene bench and per-line audit of the AI dubbing pipeline";
    license = lib.licenses.mit;
    mainProgram = "dub-bench";
    platforms = [ "x86_64-linux" ];
  };
}
