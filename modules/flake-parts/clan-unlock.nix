# packages.clan-unlock (../../tools/clan-unlock): for the devshell
# (./devShells) and Dave's desktops (../nixos/clan-unlock).
{
  perSystem = { pkgs, inputs', ... }: {
    packages.clan-unlock = pkgs.callPackage ../../tools/clan-unlock {
      clan-cli = inputs'.clan-core.packages.clan-cli;
    };
  };
}
