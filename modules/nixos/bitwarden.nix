# Bitwarden CLI (`bw`), with a curses pinentry from ./pinentry.nix.
{pkgs, ...}: {
  imports = [
    ./pinentry.nix
  ];
  environment.systemPackages = [
    # provides the executable `bw`
    pkgs.bitwarden-cli
  ];
}
