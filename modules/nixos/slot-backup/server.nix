# The borg repos of other machines' container slots (and trees), on the machine
# ./targets.nix names. One per slot, opened by the slot's own key only (the
# public halves are in vars/: a slot is served once its generator has run),
# with a size limit. The contents are encrypted on the other side
# (./default.nix): this machine can't read them.
{ config, lib, ... }:
let
  targets = import ./targets.nix;
  machine = config.clan.core.settings.machine.name;
  clients = lib.attrNames (lib.filterAttrs (_: server: server == machine) targets.clients);
  prefix = "slot-backup-";

  reposOf =
    client:
    let
      vars = config.clan.core.settings.directory + "/vars/per-machine/${client}";
      generators = lib.filter (lib.hasPrefix prefix) (
        lib.optionals (builtins.pathExists vars) (lib.attrNames (builtins.readDir vars))
      );
    in
    map (
      g:
      let
        slot = lib.removePrefix prefix g;
      in
      lib.nameValuePair "slot-${client}-${slot}" {
        path = "${targets.servers.${machine}.directory}/${client}/${slot}";
        authorizedKeys = [ (lib.trim (builtins.readFile (vars + "/${g}/key.pub/value"))) ];
        quota = targets.quotas.${client}.${slot} or targets.quota;
      }
    ) generators;
in
{
  config = lib.mkIf (clients != [ ]) {
    services.borgbackup.repos = lib.listToAttrs (lib.concatMap reposOf clients);
  };
}
