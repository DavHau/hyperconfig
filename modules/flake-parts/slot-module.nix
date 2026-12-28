# nixosModules.slot: the module every container slot's system imports
# (hyperhermes' modules/slot), exported here so slot deployers take it
# from github:DavHau/hyperconfig, plus the repair of a slot's own
# PostgreSQL after a glibc change (does nothing without one; a slot's
# bootstrap system has none and takes hyperhermes' module directly). Merges with
# all-modules.nix's nixosModules (modules/nixos/*).
{ inputs, ... }:
{
  flake.nixosModules.slot = {
    imports = [
      inputs.hyperhermes.nixosModules.slot
      ../nixos/postgres-collation
    ];
  };
}
