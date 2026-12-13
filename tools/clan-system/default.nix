# The `clan` of hyperconfig's devshell and of the flake apps
# (../../modules/flake-parts/clan-system.nix builds both): in an
# infra-space container, the container's clan wrapper, which points clan
# at the external age store and keeps it in sync with GitHub under the
# sync's lock (../../modules/nixos/infra-space/guest.nix, its header).
# The guest marks the wrapper at /etc/infra-space/clan, so it wins
# whatever PATH says: direnv puts this package first in ~/hyperconfig,
# where a raw clan-cli would fail every `clan vars` for want of the
# store. Elsewhere (Dave's desktops, other devshell users) `preferSystem`
# picks the system's clan, then `clan-cli`; no store is set there, as no
# identity outside infra-space decrypts the vars.
{
  lib,
  writeShellApplication,
  clan-cli,
  preferSystem ? false,
}:
writeShellApplication {
  name = "clan";
  text = ''
    wrapper=/etc/infra-space/clan
    if [ -x "$wrapper" ]; then
      exec "$wrapper" "$@"
    fi
    ${lib.optionalString preferSystem ''
      if [ -x /run/current-system/sw/bin/clan ]; then
        exec /run/current-system/sw/bin/clan "$@"
      fi
    ''}
    exec ${lib.getExe' clan-cli "clan"} "$@"
  '';
}
