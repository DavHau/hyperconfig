# Flake registry entry `n` pointing at this system's nixpkgs.
{pkgs, ...}: {
  nix.registry = {
    n.to = {
      type = "path";
      path = pkgs.path;
    };
  };
}
