# `nix run .#site-routers-apply -- [--dry-run] [home|playa|casa|<router> ...]`:
# converges the site routers to their part of the zt-eu bridge
# (../../home-networks/sites.nix, ../../home-networks/apply.py). Deploy edi
# first: it authorizes the routers and pins their zt-eu IPv4. Run from the
# repo root (a router without key login reads its password via clan vars).
#
# Also the post-quantum ssh listener of the routers with `pqSsh`
# (../../pkgs/dropbear-pq, built static per router CPU, `uname -m` picks
# it), whose authorized_keys are the admin keys plus roman's agent key
# (som's clan var hermes-agent-ssh-roman; its ssh_config:
# ../../machines/som/roman-pq-ssh.nix). `checks.dropbear-pq`
# (../../pkgs/dropbear-pq/test.nix) proves the binary's kex is PQ only.
{ lib, ... }:
let
  homeNetworks = import ../../home-networks { inherit lib; };
  # Dave's keys, root on every clan machine (../admin-ssh-keys.nix), first;
  # then infra-space's (shared clan var infra-space-ssh, root on every clan
  # machine too: ../nixos/infra-space/fleet-access.nix).
  adminKeys = lib.attrValues (import ../admin-ssh-keys.nix) ++ [
    (lib.trim (builtins.readFile ../../vars/shared/infra-space-ssh/id_ed25519.pub/value))
  ];
  # Roman's hermes agent `roman` on som: root on his routers through the PQ
  # listener only, never the stock dropbear (Dave, 2026-12-04).
  romanAgentKey = lib.trim (
    builtins.readFile ../../vars/per-machine/som/hermes-agent-ssh-roman/key.pub/value
  );
  # Roman's hosted Agave instance (its tenant's main key): the same root
  # there, through the same PQ listener (Dave, D69: equal access).
  romanKeys = import ../nixos/users/roman-keys.nix;
  agaveKeys = [
    romanKeys.agave-tenant
  ]
  # and his self-hosted one, which replaces it (docs/roman-agave-move.md)
  ++ lib.optional (romanKeys.agave-roman-tenant != null) romanKeys.agave-roman-tenant;
in
{
  perSystem =
    { pkgs, self', ... }:
    let
      dropbear-pq = pkgs.callPackage ../../pkgs/dropbear-pq { };
      # Both site routers are aarch64 (GL.iNet MT6000s).
      dropbear-pq-aarch64 =
        pkgs.pkgsCross.aarch64-multiplatform-musl.pkgsStatic.callPackage ../../pkgs/dropbear-pq
          { };
      pq = {
        binaries.aarch64 = lib.getExe dropbear-pq-aarch64;
        authorizedKeys = adminKeys ++ [
          romanAgentKey
        ]
        ++ agaveKeys;
      };
      states = lib.mapAttrs (_: homeNetworks.routerState adminKeys pq) homeNetworks.sites;
      program = pkgs.writeShellApplication {
        name = "site-routers-apply";
        runtimeInputs = [
          pkgs.python3
          self'.packages.fleet-ssh # ./fleet-ssh.nix
          pkgs.sshpass
          self'.packages.clan-system # ./clan-system.nix
        ];
        text = ''
          exec python3 -P ${../../home-networks/apply.py} \
            --state ${pkgs.writeText "site-routers.json" (builtins.toJSON states)} "$@"
        '';
      };
    in
    {
      apps.site-routers-apply = {
        type = "app";
        program = lib.getExe program;
      };
      packages = { inherit dropbear-pq dropbear-pq-aarch64; };
      checks.dropbear-pq = pkgs.callPackage ../../pkgs/dropbear-pq/test.nix {
        inherit dropbear-pq dropbear-pq-aarch64;
      };
      checks.dns-guard = pkgs.callPackage ../../home-networks/dns-guard-test.nix { };
    };
}
