# faster-whisper models (CTranslate2) for ./default.nix, each one
# fixed-output fetch per file at a pinned Hugging Face revision, laid out
# as faster-whisper's model directory. MIT licensed (Whisper's weights).
{ pkgs }:
let
  hf =
    {
      repo,
      rev,
      files,
    }:
    pkgs.linkFarm "faster-whisper-${baseNameOf repo}" (
      builtins.mapAttrs (
        name: hash:
        pkgs.fetchurl {
          url = "https://huggingface.co/${repo}/resolve/${rev}/${name}";
          inherit hash;
        }
      ) files
    );
in
{
  # Whisper large-v3-turbo (809M, 4 decoder layers): the quality of
  # large-v3 on German and Thai at ~1/3 its time on a CPU. The repo
  # faster-whisper's own name maps to (mobiuslabsgmbh/...), renamed on the
  # hub; the old name redirects here, same revision.
  "large-v3-turbo" = hf {
    repo = "dropbox-dash/faster-whisper-large-v3-turbo";
    rev = "0a363e9161cbc7ed1431c9597a8ceaf0c4f78fcf";
    files = {
      "config.json" = "sha256-sCU+psDTvqax4Z6RoCrP07U/RGc2Lvy1o+axbJs6m34=";
      "model.bin" = "sha256-52Yg+D1fW2nv09h+PcGAwb0h35++us/UM15eHvzAGNo=";
      "preprocessor_config.json" = "sha256-fMxixvJ2WvHztGwAybWJRCaDWgUCHIucAe7LbftUJxE=";
      "tokenizer.json" = "sha256-KXsTNyrEORYoVkT7loet08xi7ioa22DaPcJcyUwYcf0=";
      "vocabulary.json" = "sha256-xpJg8qsm1lm3w5j5orK0jtDfFsO0fXMmeC/Zy6cWkME=";
    };
  };
  # Whisper base (74M): what hermes loads per agent without this server.
  base = hf {
    repo = "Systran/faster-whisper-base";
    rev = "ebe41f70d5b6dfa9166e2c581c45c9c0cfc57b66";
    files = {
      "config.json" = "sha256-VqbYEQ0xHxnI8EceVigyx1J/FGtWcnW/yln898GE2po=";
      "model.bin" = "sha256-0BwwFIgcnG8xM8GC89KIfrbKHHiadTjFwAcZaFegpqk=";
      "tokenizer.json" = "sha256-+3tjGR6bsEUILHn9dCoxBqEsmVE6sw30oNR/pstv0Ks=";
      "vocabulary.txt" = "sha256-NM4/4cUEECez+NQpEicJk/mG28S7NM8n+VHjSh5FORM=";
    };
  };
}
