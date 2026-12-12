# Who of som's users leaves through Mullvad, and which agents may reach
# Roman's site LANs over zt-eu.
{
  config,
  inputs,
  lib,
  ...
}:
let
  # Mullvad egress rollout (../../modules/nixos/mullvad-egress): 1 = only
  # the benchmark user, 2 = also every hermes agent and SearXNG.
  mullvadStage = 2;
  agents = lib.attrNames config.services.hyperhermes.agents;
  hermesLib = inputs.hyperhermes.lib;
in
{
  # These users reach the internet only through Mullvad in Singapore, and
  # these units of theirs also resolve through it.
  hyper.mullvadEgress = {
    users = [
      "web-bench-mullvad"
    ]
    ++ lib.optionals (mullvadStage >= 2) ([ "searx" ] ++ agents);
    dns.services = lib.optionals (mullvadStage >= 2) (
      [ "searx" ]
      ++ lib.concatMap hermesLib.agentUnits agents
    );
    # The LAN's public /64: on-link, and inference.p0.contact lives on it
    # (../../modules/nixos/virtualisation.nix). p0 is our own authenticated
    # API on the LAN, so it stays direct: no detour, no exit-IP concerns.
    directPrefixes = [ "2405:9800:b901:94e3::/64" ];
  };
  # searx's uid as allocated on som, pinned so the uid rules can name it.
  users.users.searx.uid = lib.mkIf (mullvadStage >= 2) 986;
  # ../../modules/nixos/vpn.nix's Mullvad app (never logged in here) would
  # delete one of the egress' routing rules at each start and stop
  # (../../modules/nixos/mullvad-egress/egress.nix, header).
  services.mullvad-vpn.enable = lib.mkForce false;

  # zt-eu routes Roman's site LANs to every member, som included
  # (../../home-networks). Of the agents only those all of whose dashboard
  # accounts (./hermes-dashboards.nix) are roman or dave may reach them; the
  # human logins, root and system services keep them too.
  hyper.ztEuLanGuard.refusedUsers =
    let
      inherit (import ./hermes-dashboards.nix) accounts;
    in
    lib.filter (
      a:
      !(
        accounts ? ${a}
        && lib.all (o: lib.elem o [ "roman" "dave" ]) (lib.toList accounts.${a})
      )
      # the Voice PE's untrusted agent: only its HA, never the home LANs
      || a == "voice"
    ) agents;
}
