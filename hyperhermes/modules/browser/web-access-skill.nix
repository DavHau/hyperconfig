# The agents' `web-access` skill (./web-access-skill): which of this
# host's web tools to use in which order (web_search on SearXNG,
# web_extract from web-extract.nix, the Camofox browser_* tools from
# camofox.nix) and how to tell a missing domain or a rate limit from a
# bot wall. Without it the agent reached for curl with a spoofed
# User-Agent, which Cloudflare blocks on the TLS fingerprint, and
# followed hermes' bundled blocked-page-recovery, whose ladder ranks the
# real browser last. It describes tools from more than one file here, so
# it lives beside them rather than inside either.
#
# It also carries the residential proxy (./residential-proxy.nix) as the
# next step after a block: a separate residential-proxy skill, framed as
# a paid last resort and loaded only now and then, left agents stopping
# at "the site blocked me" until the user said to use it (35 of 49 block
# events on som in two weeks had no proxy attempt). Its section applies
# where browser_navigate takes a `country`.
#
# Host-scoped: it names tools only this module sets up, so it is its own
# skills root (a second entry in skills.external_dirs), not part of the
# host's other skill roots, and only the agents with the web tools
# (./options.nix) read it. Its name must stay unique across every root,
# hermes' bundled skills included, or skill_view refuses both copies as
# ambiguous.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.hyperhermes;

  skill = import ../../lib/agent-skill.nix pkgs {
    name = "web-access";
    src = lib.fileset.toSource {
      root = ./web-access-skill;
      fileset = ./web-access-skill/SKILL.md;
    };
  };
in
{
  options.services.hyperhermes.agents = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule (
        { config, ... }:
        {
          config.skillDirs = lib.mkIf (cfg.browser.enable && config.browser.enable) [
            "${skill}/share/skills"
          ];
        }
      )
    );
  };
}
