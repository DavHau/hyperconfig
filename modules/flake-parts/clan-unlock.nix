# packages.clan-unlock (../../tools/clan-unlock): for the devshell
# (./devShells) and Dave's desktops (../nixos/clan-unlock).
{
  perSystem = { pkgs, self', ... }: {
    packages.clan-unlock = pkgs.callPackage ../../tools/clan-unlock {
      inherit (self'.packages) clan-system;
    };
  };
}
