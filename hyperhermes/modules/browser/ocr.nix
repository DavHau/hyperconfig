# OCR for the agents on the deployment's own hardware (browser.ocr.baseUrl,
# a Firecrawl-Parse-compatible server the site runs):
#   - read_file: a fully scanned PDF raises anydoc's NeedsOcrError, and
#     hermes then sends the PDF through anydoc's Firecrawl Parse client.
#     file_tools.hosted_ocr_url (hyperhermes' hermes-hosted-ocr-url.patch)
#     points that client at our endpoint instead of api.firecrawl.dev,
#     without the agent's Firecrawl key. Pointing FIRECRAWL_API_URL there
#     instead would also hand hermes' Firecrawl web and browser providers
#     to an endpoint that only parses.
#   - the `ocr` CLI and its skill, for what read_file does not OCR: the
#     scanned pages of a partly scanned PDF, and document images. The
#     skill's name also answers read_file's NEEDS OCR hint ("check whether
#     an OCR skill is available").
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.hyperhermes;

  ocrCli = pkgs.writeShellScriptBin "ocr" ''
    OCR_URL=${lib.escapeShellArg cfg.browser.ocr.baseUrl} exec ${lib.getExe pkgs.python3} -P ${./ocr-cli.py} "$@"
  '';

  skill = import ../../lib/agent-skill.nix pkgs {
    name = "ocr";
    src = lib.fileset.toSource {
      root = ./ocr-skill;
      fileset = ./ocr-skill/SKILL.md;
    };
    packages = [ ocrCli ];
  };
in
{
  # Per agent (./options.nix says why not host-wide).
  options.services.hyperhermes.agents = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule (
        { config, ... }:
        {
          config =
            lib.mkIf (cfg.browser.enable && cfg.browser.ocr.baseUrl != null && config.browser.enable)
              {
                settings.file_tools.hosted_ocr_url = cfg.browser.ocr.baseUrl;
                skillDirs = [ "${skill}/share/skills" ];
                extraPackages = [ ocrCli ];
              };
        }
      )
    );
  };
}
