# packages.router-cm-beryl (../../tools/router-cm-beryl) and
# `nix run .#home-dhcp-apply -- [--dry-run]`: converges the home Beryl's
# static DHCP leases to sites.home.router.dhcp.reservations in
# ../../home-networks/sites.nix (undeclared host sections deleted). The
# tool's global options (`-J root@bam.d`, `-v`) go in ROUTER_CM_BERYL_ARGS.
# Run from the repo root: the password comes from `clan vars get amy
# router-cm-beryl/password`. checks.router-cm-beryl-dhcp runs the converge
# logic against a real uci on a scratch config.
{ lib, ... }:
let
  homeNetworks = import ../../home-networks { inherit lib; };
in
{
  perSystem =
    { pkgs, self', ... }:
    let
      tool = pkgs.callPackage ../../tools/router-cm-beryl { };
      program = pkgs.writeShellApplication {
        name = "home-dhcp-apply";
        runtimeInputs = [ self'.packages.clan-system ]; # ./clan-system.nix
        text = ''
          # shellcheck disable=SC2086
          exec ${lib.getExe tool} ''${ROUTER_CM_BERYL_ARGS:-} dhcp-reservations converge \
            --state ${pkgs.writeText "home-dhcp.json" (builtins.toJSON homeNetworks.homeDhcpState)} "$@"
        '';
      };
    in
    {
      packages.router-cm-beryl = tool;
      apps.home-dhcp-apply = {
        type = "app";
        program = lib.getExe program;
      };
      checks.router-cm-beryl-dhcp =
        pkgs.runCommand "router-cm-beryl-dhcp-test"
          {
            nativeBuildInputs = [
              pkgs.uci
              (pkgs.python3.withPackages (ps: [ ps.pytest ]))
            ];
          }
          ''
            cp -r ${../../tools/router-cm-beryl}/. src && chmod -R u+w src && cd src
            python -m pytest -q -p no:cacheprovider tests
            touch $out
          '';
    };
}
