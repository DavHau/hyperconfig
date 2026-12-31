# The agents' opt-in residential proxy (browser.residentialProxy.url): an
# authenticated forward proxy on this host that exits through home
# connections (hyperconfig: modules/nixos/residential-proxy, Evomi), for
# sites that block the host's own egress. Off unless the host sets the URL.
#
# Never the first try. Where it is used:
#   - web_extract (the web-local-extract plugin, ./web-extract): a page
#     blocked from this host's IP, or whose site does not answer it at
#     all (no connection or TLS handshake), is fetched once more through the proxy
#     by itself, exit in the URL's country (autoFallback below; capped per
#     agent process and hour, off for an hour after a 402, never for
#     search-engine result pages); its `country` parameter (core patch
#     ../core/patches/hermes-web-extract-country.patch, offered only on
#     hosts with the proxy) fetches through the proxy on request, also in
#     execute_code. It replaced the separate web_extract_residential tool;
#   - browser_navigate's `country` (the camofox plugin's navigate wrapper,
#     ../../pkgs/hermes-camofox-plugin): puts this task's browser onto the
#     proxy (`off` back), a separate browser context per task and country
#     on a sticky exit (the server's residential plugin,
#     ../../pkgs/camofox-browser/residential-plugin); a subagent or cron
#     run in a context of its own switches by itself for a host whose
#     page stays a block page or that does not answer, everyone else gets a `next` naming the
#     call. It replaced the separate browser_residential tool;
#   - the `web-access` skill (./web-access-skill.nix) tells the agent all
#     of this: the proxy is its next step after a block, never the user's
#     (no logins to the owner's accounts unless asked; no media, large
#     files or search-result pages through it; the 402 when the traffic
#     is gone). It absorbed the former residential-proxy skill;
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
  ...
}:
let
  cfg = config.services.hyperhermes;
  rp = cfg.browser.residentialProxy;
in
{
  options.services.hyperhermes.browser.residentialProxy = with lib; {
    url = mkOption {
      type = types.nullOr (types.strMatching "http://127\\.0\\.0\\.1:[0-9]+");
      default = null;
      example = "http://127.0.0.1:8897";
      description = ''
        The host's residential forward proxy (HTTP, CONNECT), on loopback.
        Null: no residential parameters, automatic retries or variables exist.
      '';
    };
    defaultCountry = mkOption {
      type = types.strMatching "[A-Z]{2}";
      default = "SG";
      description = ''
        The proxy's default exit country: the tools' automatic retries for
        URLs without a country TLD, and the skill's text.
      '';
    };
    autoFallback = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Whether the agents' tools use the proxy by themselves when a site
        blocks this host (web_extract retries once through it what is blocked or does not answer directly;
        a subagent's or cron run's browser switches for a host whose page
        stays a block page or that does not answer). Rendered as HERMES_RESIDENTIAL_AUTO ("1"/"0",
        mkDefault: an agent can override it in its `environment`). Off: only
        explicit requests (web_extract's and browser_navigate's `country`)
        use the proxy.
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
          };
        }
      )
    );
  };
}
