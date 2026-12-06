# searxng-canary: is web_search's SearXNG (../../../hyperhermes/modules/
# browser/searxng.nix, 127.0.0.1:8890) still answering with relevant
# results? Every 10 min a oneshot sends one fixed test query (no user
# data, rotating through ./canary.py's list) the way hermes' web_search
# does and writes Prometheus metrics for Alloy (../textfile-metrics.nix);
# the alerts live in ../monitoring-alerts.nix (searxng-degraded).
#
# "Relevant" is cheap on purpose (./canary.py): a query passes when one of
# its expected domains is in the top 5 result URLs, the 5 hermes keeps;
# an engine is on topic when its own top 5 carries the query's domains or
# terms, junk when it answers off topic. Metrics: queries sent and
# relevant, results, engines answering, on topic and junk (per engine
# too), the ones SearXNG reports unresponsive/suspended
# (`unresponsive_engines`, per engine with a short class of its error),
# and the run's timestamp (staleness). The verdict on fixtures recorded
# from a junk and a good state is the flake check `searxng-canary`
# (./test.nix).
#
# ./package.nix is the script as a command, so other gates judge with the
# same queries: ./candidate.nix, the nightly bump's scratch instance of a
# candidate SearXNG build, runs it.
#
# The unit queries loopback only; the engines' traffic is searx's own. On
# som the general engines run on the paid residential proxy
# (../residential-proxy): one query per run, ~30 KB of proxy traffic, ~4 MB
# a day. Pass: that query relevant, at least two engines on topic, none
# junk.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  dir = "/run/searxng-canary";
  canary = import ./package.nix { inherit pkgs; };
in
{
  imports = [
    ./candidate.nix
    ../textfile-metrics.nix
  ];

  # With searx off, Alloy's textfile block below goes too; the last .prom
  # file (RuntimeDirectoryPreserve) is removed as well, so nothing stale
  # is left to export if the collector ever comes back.
  config = lib.mkMerge [
    (lib.mkIf (!config.services.searx.enable) {
      systemd.tmpfiles.rules = [ "R ${dir} - - - -" ];
    })
    (lib.mkIf config.services.searx.enable {
      hyper.textfileMetrics.searxng-canary = {
        directory = dir;
        unit = "searxng-canary";
        onBoot = "5min";
        interval = "10min";
        timerConfig.RandomizedDelaySec = "1min";
        keep = "searxng_canary_.*";
        service = {
          description = "Search canary against the local SearXNG, for Alloy";
          after = [ "searx.service" ];
          serviceConfig = {
            DynamicUser = true;
            RuntimeDirectoryMode = "0755";
            # Loopback HTTP only.
            IPAddressAllow = [ "localhost" ];
            IPAddressDeny = "any";
            ProtectSystem = "strict";
            ProtectHome = true;
            PrivateTmp = true;
            NoNewPrivileges = true;
          };
          # A failed verdict is a metric, not a failed unit (that would page
          # twice, through fleet-unit-failed too). A crash leaves the old file,
          # whose timestamp the staleness alert catches. canary.py renames
          # its file into place itself.
          script = ''
            ${lib.getExe canary} --url http://127.0.0.1:${toString config.services.searx.settings.server.port} \
              --queries 1 --rotate 600 --min-relevant 1 --min-engines 2 --max-junk 0 \
              --prom ${dir}/searxng.prom || true
          '';
        };
      };
    })
  ];
}
