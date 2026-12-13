# packages.clan-system: the `clan` every flake app and tool that shells
# out to clan runs (./apps.site-routers-apply.nix, its two siblings
# home-assistant-apply and playa-isp-apply, ../../tools/clan-unlock); and
# packages.clan-devshell, the devshell's `clan` (./devShells). Both are
# ../../tools/clan-system: in infra-space the container's clan wrapper
# (store + sync with GitHub, ../nixos/infra-space/guest.nix), whatever
# PATH says. Elsewhere clan-system runs the system's clan, else the
# bundled clan-cli (as the `clan` Dave types on his desktops); the
# devshell's runs its clan-cli on the daemon's parallel-downloads nix.
{ inputs, ... }:
{
  perSystem =
    {
      pkgs,
      inputs',
      system,
      ...
    }:
    {
      packages.clan-system = pkgs.callPackage ../../tools/clan-system {
        inherit (inputs'.clan-core.packages) clan-cli;
        preferSystem = true;
      };
      # clan-cli's wrapper prepends its own bundled nix (pinned upstream)
      # to PATH, so the client-side nix clan uses (nix copy, flake fetches)
      # is whatever this override says, not what's on the devshell PATH.
      # Point it at the parallel-downloads build the daemon runs
      # (../nixos/nix.nix).
      packages.clan-devshell = pkgs.callPackage ../../tools/clan-system {
        clan-cli = inputs'.clan-core.packages.clan-cli.override {
          nix = inputs.nix.packages.${system}.default;
        };
      };
    };
}
