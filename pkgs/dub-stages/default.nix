# The real stage program of AI dubbing (docs/ai-dubbing.md, Stage API):
# `dub-stage <kind> <taskdir>`, the recipe the A/B on vit picked (BandIt v2
# separation, Nemotron diarization + whole-film voice clustering + an LLM
# cast step, Qwen3-ASR + forced aligner, Claude translation with a syllable
# budget, per-line OmniVoice + VoxCPM2 (+ Thai LoRA) or Confucius4-TTS takes
# chosen by back-transcription, fit and similarity, LLM shortening rounds;
# header of ./dub_stages/stage.py).
#
# Two Python environments over nixpkgs' python3 set, because the models
# need two transformers versions: "front" (transformers 5.27.1: the
# separation, ASR/aligner/diarization and the QA scoring, also runs the
# orchestrator) and "tts" (5.22.2: OmniVoice and VoxCPM2). Each GPU step
# is a child process of one of them. torch is nixpkgs' torch-bin (the
# official CUDA 13.2 wheel, sm_120 included; the source build would be
# hours of nvcc) in both, torchaudio likewise. Missing from nixpkgs and
# packaged here from PyPI wheels (hash-pinned): omnivoice, voxcpm;
# Confucius4-TTS's model code from its repo at a pinned commit; BandIt
# v2's model code and seed-tts-eval's speaker-similarity model come from
# their upstream repos at pinned commits. PyThaiNLP is the one subtitle-ai
# packages. Model weights are not in the store: fetched at pinned
# revisions into $HF_HOME on first use (./dub_stages/models.py).
# checkPhase runs ./tests (decision logic, SIGTERM -> exit 75, the voice
# stage end to end with fake GPU steps).
{
  lib,
  python3,
  fetchPypi,
  fetchFromGitHub,
  rubberband,
  cacert,
  makeWrapper,
  stdenvNoCC,
  callPackage,
}:
let
  # torch-bin everywhere torch is asked for (accelerate, kernels, ...) and
  # one transformers version per environment
  pythonWith =
    transformersVersion: transformersHash:
    let
      py = python3.override {
        self = py;
        packageOverrides = final: prev: {
          torch = final.torch-bin;
          torchaudio = final.torchaudio-bin;
          # its test suite wants torchvision and a GPU
          accelerate = prev.accelerate.overridePythonAttrs { doCheck = false; };
          transformers = prev.transformers.overridePythonAttrs (old: {
            version = transformersVersion;
            src = fetchFromGitHub {
              owner = "huggingface";
              repo = "transformers";
              tag = "v${transformersVersion}";
              hash = transformersHash;
            };
            # >= 5.27 lists kernels (the hub-kernel loader: it would fetch
            # and run kernel code from the Hub; off via USE_HUB_KERNELS=0)
            pythonRemoveDeps = (old.pythonRemoveDeps or [ ]) ++ [ "kernels" ];
          });
        };
      };
    in
    py;
  pyFront = pythonWith "5.27.1" "sha256-UB1IoESLyk5y36ghjG7jCWLvs5k/7rlIybh6XYPB/88=";
  pyTts = pythonWith "5.22.2" "sha256-+6aIjM1QoEAOTja6VHCW3fR8IdMcB5c9LqpYynDnn9E=";

  wheel =
    ps:
    {
      pname,
      version,
      hash,
      dependencies,
      removeDeps,
      imports,
      license,
    }:
    ps.buildPythonPackage {
      inherit pname version dependencies;
      format = "wheel";
      src = fetchPypi {
        inherit pname version hash;
        format = "wheel";
        dist = "py3";
        python = "py3";
      };
      pythonRemoveDeps = removeDeps;
      # importing pulls torch's CUDA libraries: fine without a GPU
      pythonImportsCheck = imports;
      meta.license = license;
    };

  omnivoice =
    ps:
    wheel ps {
      pname = "omnivoice";
      version = "0.2.1";
      hash = "sha256-I/ET71ERahYwi1XEwqycCO/KfftZSAL1yK37dSMxPMw=";
      dependencies = with ps; [
        accelerate
        librosa
        numpy
        pydub
        soundfile
        torch
        torchaudio
        transformers
      ];
      # web demo, training and data tooling only
      removeDeps = [
        "gradio"
        "tensorboardx"
        "webdataset"
      ];
      imports = [ "omnivoice" ];
      license = lib.licenses.asl20;
    };
  voxcpm =
    ps:
    wheel ps {
      pname = "voxcpm";
      version = "2.0.3";
      hash = "sha256-JNpYow0JSp6afq1FCunP/aDTHq66YgthrZkXndh+SGs=";
      dependencies = with ps; [
        addict
        einops
        huggingface-hub
        inflect
        librosa
        numpy
        pydantic
        regex
        safetensors
        simplejson
        sortedcontainers
        soundfile
        torch
        torchaudio
        tqdm
        transformers
      ];
      # web demo, training, the optional denoiser (modelscope) and text
      # normaliser (wetext, only with normalize=True): not used here
      removeDeps = [
        "argbind"
        "datasets"
        "funasr"
        "gradio"
        "matplotlib"
        "modelscope"
        "spaces"
        "torchcodec"
        "wetext"
      ];
      imports = [ "voxcpm" ];
      license = lib.licenses.asl20;
    };

  pythainlp =
    ps:
    (callPackage ../../modules/nixos/subtitle-ai/package.nix { python3Packages = ps; })
    .passthru.pythainlp;

  frontEnv = pyFront.withPackages (
    ps: with ps; [
      accelerate
      librosa
      numpy
      pyannote-core
      (pythainlp ps)
      python-crfsuite
      pyyaml
      scikit-learn
      sentencepiece
      soundfile
      torch
      torchaudio
      transformers
    ]
  );
  ttsEnv = pyTts.withPackages (ps: [
    (omnivoice ps)
    (voxcpm ps)
    ps.soundfile
    # Confucius4-TTS (./dub_stages/c4tts.py): its text normaliser and config,
    # numbers spelled in the target language
    ps.num2words
    ps.inflect
    ps.regex
    ps.pyyaml
    ps.scipy
  ]);

  # BandIt v2 model code (MIT), Lightning base class swapped for nn.Module
  msst = fetchFromGitHub {
    owner = "ZFTurbo";
    repo = "Music-Source-Separation-Training";
    rev = "3e6b5011d1a1cd827bd755e87604b11e1d659d5c";
    hash = "sha256-K9w5CMJh8Z6WMscfuUj2IrUH1YR6cdnGHiOLGdMCi4w=";
  };
  # Confucius4-TTS model code (Apache-2.0; recipe N): imported by
  # ./dub_stages/c4tts.py from $DUB_C4_SRC, only inference modules used
  confucius4 = fetchFromGitHub {
    owner = "netease-youdao";
    repo = "Confucius4-TTS";
    rev = "0267ef80fa29366dfa5a18edd93f0771e145f8ed";
    hash = "sha256-eBQjTy8KfRCrB6pIH3lRzjNL+FR6ONF7nDlm4cCi72A=";
  };
  # seed-tts-eval's SIM model in plain transformers (Apache-2.0)
  ttsLeaderboard = fetchFromGitHub {
    owner = "huggingface";
    repo = "open-tts-leaderboard";
    rev = "6d6f58d81279bc3305718f04c0ab962fcee9d482";
    hash = "sha256-nipJk9PvnzwLfbcn8vQmGzLrYyz/qjodqtLbo2CS9x0=";
  };
in
stdenvNoCC.mkDerivation {
  pname = "dub-stages";
  version = "0.1.0";
  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./dub_stages
      ./tests
    ];
  };
  nativeBuildInputs = [ makeWrapper ];
  # the front environment (a runtime dependency anyway): the voice-stage
  # test needs numpy/soundfile/librosa
  nativeCheckInputs = [ frontEnv ];
  doCheck = true;
  dontConfigure = true;
  dontBuild = true;
  checkPhase = ''
    runHook preCheck
    HOME=$TMPDIR NUMBA_CACHE_DIR=$TMPDIR PYTHONPATH=$PWD ${frontEnv}/bin/python3 -m unittest discover -s tests -v
    # the Confucius4 text normaliser runs in the tts environment
    HOME=$TMPDIR PYTHONPATH=$PWD ${ttsEnv}/bin/python3 -m unittest discover -s tests -p test_c4tts.py -v
    runHook postCheck
  '';
  installPhase = ''
    runHook preInstall
    lib=$out/lib/dub-stages
    mkdir -p $lib/dub_stages/vendor/bandit_v2 $out/bin
    cp dub_stages/*.py dub_stages/*.yaml dub_stages/*.npy $lib/dub_stages/
    touch $lib/dub_stages/vendor/__init__.py $lib/dub_stages/vendor/bandit_v2/__init__.py
    cp ${msst}/models/bandit_v2/*.py $lib/dub_stages/vendor/bandit_v2/
    substituteInPlace $lib/dub_stages/vendor/bandit_v2/bandit.py \
      --replace-fail "import pytorch_lightning as pl" \
        "import torch.nn as _nn
    class pl: LightningModule = _nn.Module"
    cp ${ttsLeaderboard}/transformers/score_similarity.py $lib/dub_stages/vendor/
    cp ${msst}/LICENSE $lib/dub_stages/vendor/bandit_v2/LICENSE
    cp ${ttsLeaderboard}/LICENSE $lib/dub_stages/vendor/LICENSE.score_similarity
    makeWrapper ${frontEnv}/bin/python3 $out/bin/dub-stage \
      --add-flags "-m dub_stages.stage" \
      --prefix PYTHONPATH : $lib \
      --set DUB_FRONT_PY ${frontEnv}/bin/python3 \
      --set DUB_TTS_PY ${ttsEnv}/bin/python3 \
      --set DUB_C4_SRC ${confucius4} \
      --set-default DUB_RUBBERBAND ${lib.getExe' rubberband "rubberband"} \
      --set-default SSL_CERT_FILE ${cacert}/etc/ssl/certs/ca-bundle.crt \
      --set-default TRITON_LIBCUDA_PATH /run/opengl-driver/lib \
      --set USE_HUB_KERNELS 0 \
      --set PYTHONDONTWRITEBYTECODE 1
    runHook postInstall
  '';
  passthru = { inherit frontEnv ttsEnv; };
  meta = {
    description = "AI dubbing stage program (separation, ASR, LLM translation, voice cloning) for dub-worker";
    license = lib.licenses.mit;
    mainProgram = "dub-stage";
    platforms = [ "x86_64-linux" ];
  };
}
