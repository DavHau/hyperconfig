# The agents' opt-in residential proxy (browser.residentialProxy.url): an
# authenticated forward proxy on this host that exits through home
# connections (hyperconfig: modules/nixos/residential-proxy, Evomi), for
# sites that block the host's own egress. Off unless the host sets the URL.
#
# Never the first try. Where it is used:
#   - web_extract (the web-local-extract plugin, ./web-extract): a page
#     blocked from this host's IP is fetched once more through the proxy
#     by itself, exit in the URL's country (autoFallback below; capped per
#     agent process and hour, off for an hour after a 402, never for
#     search-engine result pages); its `country` parameter (core patch
#     ../core/patches/hermes-web-extract-country.patch, offered only on
#     hosts with the proxy) fetches through the proxy on request, also in
#     execute_code. It replaced the separate web_extract_residential tool;
#   - browser_residential (the camofox plugin's extra tool,
#     ../../pkgs/hermes-camofox-plugin): turns the agent's Camofox session
#     onto the proxy (and `off` back), a separate browser context per
#     chosen country; the server's residential plugin
#     (../../pkgs/camofox-browser/residential-plugin);
#   - the `residential-proxy` skill (./residential-proxy-skill): when to use
#     it (after a block; never for logins to the owner's accounts unless
#     asked), costs, countries, the error when the traffic is gone;
#   - in the agent's .env: RESIDENTIAL_PROXY_URL (also for the terminal,
#     curl -x), RESIDENTIAL_PROXY_COUNTRY (defaultCountry) and
#     HERMES_RESIDENTIAL_AUTO (autoFallback, "1"/"0"; the browser side
#     reads it too).
# SearXNG's engines that the host's egress cannot reach go through it:
# those the host lists (browser.residentialProxy.searxngEngines, ./searxng.nix).
#
# The URL carries no secret: the proxy holds the provider's credentials
# and decides who may connect (the host's job; hyperconfig gates the port
# by uid). The country rides the proxy username (`sg`, `us-session-<id>`).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.hyperhermes;
  rp = cfg.browser.residentialProxy;
  skill = import ../../lib/agent-skill.nix pkgs {
    name = "residential-proxy";
    src = lib.fileset.toSource {
      root = ./residential-proxy-skill;
      fileset = ./residential-proxy-skill/SKILL.md;
    };
  };
in
{
  options.services.hyperhermes.browser.residentialProxy = with lib; {
    url = mkOption {
      type = types.nullOr (types.strMatching "http://127\\.0\\.0\\.1:[0-9]+");
      default = null;
      example = "http://127.0.0.1:8897";
      description = ''
        The host's residential forward proxy (HTTP, CONNECT), on loopback.
        Null: none of the residential tools, skill or variables exist.
      '';
    };
    defaultCountry = mkOption {
      type = types.strMatching "[A-Z]{2}";
      default = "SG";
      description = ''
        The proxy's default exit country: the skill's text, and web_extract's
        automatic retry for URLs without a country TLD.
      '';
    };
    autoFallback = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Whether the agents' tools use the proxy by themselves when a site
        blocks this host (web_extract retries a blocked page through it once).
        Rendered as HERMES_RESIDENTIAL_AUTO ("1"/"0", mkDefault: an agent can
        override it in its `environment`). Off: only explicit requests
        (web_extract's `country`, browser_residential) use the proxy.
      '';
    };
    owner = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "Account the proxy listens as (static uid), for the agents' localEndpoints; null: unknown.";
    };
    searxngEngines = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = [
        "duckduckgo"
        "google cse"
      ];
      description = ''
        SearXNG engines that always go through the proxy (and are switched
        on): those that block the host's own egress (./searxng.nix).
      '';
    };
  };

  options.services.hyperhermes.agents = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule (
        { config, ... }:
        {
          config = lib.mkIf (cfg.browser.enable && config.browser.enable && rp.url != null) {
            environment.RESIDENTIAL_PROXY_URL = lib.mkDefault rp.url;
            environment.RESIDENTIAL_PROXY_COUNTRY = lib.mkDefault rp.defaultCountry;
            environment.HERMES_RESIDENTIAL_AUTO = lib.mkDefault (if rp.autoFallback then "1" else "0");
            localEndpoints.residential-proxy = {
              port = lib.toInt (lib.elemAt (builtins.match "http://127\\.0\\.0\\.1:([0-9]+)" rp.url) 0);
              inherit (rp) owner;
            };
            skillDirs = [ "${skill}/share/skills" ];
          };
        }
      )
    );
  };
}
