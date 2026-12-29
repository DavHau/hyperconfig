# nixosModules.slot: the module every container slot's system imports
# (hyperhermes' modules/slot), exported here so slot deployers take it
# from github:DavHau/hyperconfig, plus our security fixes for programs the
# slot's own nixpkgs has too old (../nixos/security-fixes/slot.nix) and the
# repair of a slot's own PostgreSQL after a glibc change (does nothing
# without one). A slot's bootstrap system has neither and takes hyperhermes'
# module directly. Merges with all-modules.nix's nixosModules
# (modules/nixos/*).
{ inputs, ... }:
{
  flake.nixosModules.slot = {
    imports = [
      inputs.hyperhermes.nixosModules.slot
      ../nixos/postgres-collation
      (import ../nixos/security-fixes/slot.nix).module
    ];
  };
}
