# Minimal stand-ins for the options ./default.nix sets on other modules
# (clan vars at /run/test-vars/<generator>/<file>, mullvad-egress, lan-front,
# hyperhermes, infra-space), for the VM tests ./native-test.nix and
# ./restart-test.nix.
{ pkgs }:
    { lib, ... }:
    {
      options = {
        clan.core.vars.generators = lib.mkOption {
          type = lib.types.attrsOf (
            lib.types.submodule (
              { name, ... }:
              let
                generator = name;
              in
              {
                freeformType = lib.types.attrsOf lib.types.anything;
                options.files = lib.mkOption {
                  default = { };
                  type = lib.types.attrsOf (
                    lib.types.submodule (
                      { name, ... }:
                      {
                        freeformType = lib.types.attrsOf lib.types.anything;
                        options.path = lib.mkOption {
                          type = lib.types.str;
                          default = "/run/test-vars/${generator}/${name}";
                        };
                        options.restartUnits = lib.mkOption {
                          type = lib.types.listOf lib.types.str;
                          default = [ ];
                        };
                      }
                    )
                  );
                };
              }
            )
          );
        };
        clan.core.state = lib.mkOption { type = lib.types.anything; };
        hyper.mullvadEgress = {
          crawler = lib.mkOption { default = "crawler"; };
          torrent = lib.mkOption { default = "crawler"; };
          tunnels = lib.mkOption {
            type = lib.types.attrsOf (
              lib.types.submodule {
                options = {
                  interface = lib.mkOption { default = "wg-mv-crawler"; };
                  dnsAddress = lib.mkOption { default = "127.0.0.153"; };
                  addresses = lib.mkOption { default = [ ]; };
                  portForward = {
                    enable = lib.mkOption { default = false; };
                    restartUnits = lib.mkOption { type = lib.types.listOf lib.types.str; default = [ ]; };
                  };
                  users = lib.mkOption { type = lib.types.listOf lib.types.str; default = [ ]; };
                  restartOnExitChange = lib.mkOption { type = lib.types.listOf lib.types.str; default = [ ]; };
                };
              }
            );
            default = { };
          };
          dns.services = lib.mkOption { type = lib.types.listOf lib.types.str; default = [ ]; };
        };
        hyper.infraSpace = {
          hermes = lib.mkOption { default = false; };
          guestModules = lib.mkOption { type = lib.types.anything; };
        };
        services.hyperhermes.skillDirs = lib.mkOption { type = lib.types.anything; };
        services.hyperhermes.agents = lib.mkOption { type = lib.types.anything; };
        hyper.lanFront.sites = lib.mkOption { type = lib.types.anything; };
      };
      # as on the machines: a unit script that shellcheck refuses fails here,
      # not first in som's system build
      config.systemd.enableStrictShellChecks = true;
    }
