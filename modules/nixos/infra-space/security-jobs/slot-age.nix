# slot-age (./slot_age.py), its tests run at build. Used by ../security-jobs.nix.
{
  pkgs,
  # the names ssh takes, `<machine>.d`
  machines,
}:
let
  # machine -> slot -> who updates it. An agent's slot belongs to whoever signs
  # in to that agent; one missing here is told as "owner not noted".
  accounts = pkgs.lib.mapAttrs (
    _: a: pkgs.lib.concatStringsSep " and " (pkgs.lib.toList a)
  ) (import ../../../../machines/som/hermes-dashboards.nix).accounts;
  owners = {
    som = accounts // {
      # the agent thaigersprint's
      thaiger = accounts.thaigersprint;
      stefan-pq = "stefan";
      asof = "dave";
      asof-agents = "dave";
      mm = "dave";
    };
    nas.roman = accounts.roman;
  };
  config = pkgs.writeText "slot-age.json" (builtins.toJSON { inherit machines owners; });
in
pkgs.runCommand "slot-age"
  {
    nativeBuildInputs = [
      pkgs.python3
      pkgs.makeWrapper
    ];
    meta.mainProgram = "slot-age";
  }
  ''
    cp ${./slot_age.py} slot_age.py
    cp ${./test_slot_age.py} test_slot_age.py
    python3 -m unittest -v test_slot_age
    makeWrapper ${pkgs.python3}/bin/python3 $out/bin/slot-age \
      --add-flags "-P ${./slot_age.py}" \
      --set SLOT_AGE_CONFIG ${config} \
      --prefix PATH : ${pkgs.lib.makeBinPath [ pkgs.openssh ]}
  ''
