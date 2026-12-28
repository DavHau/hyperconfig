# infra-space's evaluations and checks; vit's GPU and voice services come first.
{
  imports = [ ../../modules/nixos/remote-checks ];

  hyper.remoteChecks = {
    enable = true;
    # 40, not 50: about 60 GiB is what the GC reaches here, and a build needs 15 on top.
    keepDiskGiB = 40;
    # The servers that load the models, not the socket proxies before them.
    # Not dub-worker: batch work, whose own reading would stop the line.
    protect = [
      "speech-stt.service"
      "speech-tts.service"
      "speech-translate.service"
      "container@hermes-voice.service"
      "ocr-parse.service"
      "ocr-llama.service"
      "llama-cpp.service" # captchakraken's
    ];
  };
}
