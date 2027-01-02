# Every integration that Home Assistant on cm-pi uses has its Python packages
# (checks.x86_64-linux.cm-pi-home-assistant). HA runs with --skip-pip, so a
# package that ./home-assistant.nix does not bring is an entry that fails at
# every start. Compares the requirements in HA's own manifests with the packages
# of cm-pi's unit; only reads the riscv64 files, runs nothing of them. Names
# count, versions don't (as in nixpkgs).
{ pkgs, config }:
let
  inherit (pkgs) lib;
  cfg = config.services.home-assistant;

  # default_config from cm-pi's configuration.yaml, the integration HA offers
  # for the TV, and the domains of the config entries (/var/lib/hass/.storage,
  # made in HA's UI): add one here when you add an entry there. Our own
  # components are checked when they are built.
  inUse = [
    "analytics"
    "androidtv_remote"
    "backup"
    "default_config"
    "esphome"
    "google_translate"
    "marketplace"
    "mcp_server"
    "met"
    "mobile_app"
    "owntracks"
    "radio_browser"
    "shopping_list"
    "sun"
    "wyoming"
    "zha"
  ];

  # Missing on purpose, with the reason.
  without = {
    # imported only when signed in to Home Assistant Cloud, which nobody is;
    # a long cross build
    cloud = [ "openai" ];
  };

  input = pkgs.writeText "input.json" (
    builtins.toJSON {
      components = "${cfg.finalPackage}/${cfg.finalPackage.python3Packages.python.sitePackages}/homeassistant/components";
      # lists the packages of HA itself; the unit adds those of the integrations
      program = "${cfg.finalPackage}/bin/.hass-wrapped";
      path = lib.splitString ":" config.systemd.services.home-assistant.environment.PYTHONPATH;
      domains = lib.unique (inUse ++ cfg.extraComponents);
      inherit without;
    }
  );
in
pkgs.runCommand "cm-pi-home-assistant" { nativeBuildInputs = [ pkgs.python3 ]; } ''
  python3 -P ${./home-assistant-test.py} ${input}
  touch $out
''
