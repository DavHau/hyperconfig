# Roman's container slot on nas. Rebuild inside the slot, as root:
#   nixos-rebuild switch --flake /etc/nixos#roman
# nixosModules.slot (from hyperconfig) must stay imported: it carries the
# nspawn settings and the sshd keys nas hands in.
{
  inputs.hyperconfig.url = "github:DavHau/hyperconfig";
  inputs.nixpkgs.follows = "hyperconfig/nixpkgs";
  outputs =
    { hyperconfig, nixpkgs, ... }:
    {
      nixosConfigurations.roman = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [
          hyperconfig.nixosModules.slot
          ./configuration.nix
        ];
      };
    };
}
