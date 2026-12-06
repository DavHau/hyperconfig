# packages.clan-system: the `clan` every flake app and tool that shells
# out to clan runs (./apps.site-routers-apply.nix, its two siblings
# home-assistant-apply and playa-isp-apply, ../../tools/clan-unlock). It runs
# the system's clan, else the bundled clan-cli. In infra-space the
# system's clan is the wrapper that points clan at the external age store
# (CLAN_AGE_STORE_DIR) and syncs it with GitHub around writes
# (../nixos/infra-space/guest.nix); a raw clan-cli there fails every
# `vars get` for want of the store. Elsewhere (Dave's desktops: the plain
# clan-cli of ../nixos/packages.nix) it behaves as the `clan` he types.
{
  perSystem = { pkgs, inputs', ... }: {
    packages.clan-system = pkgs.writeShellApplication {
      name = "clan";
      text = ''
        clan=/run/current-system/sw/bin/clan
        [ -x "$clan" ] || clan=${inputs'.clan-core.packages.clan-cli}/bin/clan
        exec "$clan" "$@"
      '';
    };
  };
}
