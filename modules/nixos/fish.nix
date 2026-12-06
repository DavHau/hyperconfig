# Fish as the default shell for all users.
{config, pkgs, ...}: {
  users.defaultUserShell = pkgs.fish;
  programs.fish.enable = true;
}
