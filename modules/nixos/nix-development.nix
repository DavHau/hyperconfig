# Nix development tools: nixos-shell.
{pkgs, ...}: {
  environment.systemPackages = [
    pkgs.nixos-shell
  ];
}
