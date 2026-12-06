# The `grmpf` user: Dave's desktop account on amy (uid 1000 there; dave is
# 1001), with dave's password and home-manager profile.
{ config, pkgs, lib, ... }:
{
  users.users.grmpf = {
    isNormalUser = true;
    hashedPasswordFile = config.users.users.dave.hashedPasswordFile;
    # Dave's key (../admin-ssh-keys.nix), with its old comment.
    openssh.authorizedKeys.keys = [ "${(import ../admin-ssh-keys.nix).dave} grmpf@grmpf-ThinkPad-T460p" ];
    extraGroups = [ "wheel" "networkmanager" "audio" "ledger" "plugdev" "dialout" ];
    # shell = pkgs.fish;
    autoSubUidGidRange = true;
  };
  users.extraUsers.grmpf.extraGroups = lib.optional config.virtualisation.podman.enable "podman" ++ [ "input" ];

  home-manager.users.grmpf = {
    home.stateVersion = "22.11";
    programs.rbw.enable = true;
    imports = [
      ../home-manager/common.nix
      ../home-manager/htop
      ../home-manager/firefox.nix
      ../home-manager/fish-ai.nix
    ];
  };

  nix.settings.trusted-users = [ "grmpf" ];
}
