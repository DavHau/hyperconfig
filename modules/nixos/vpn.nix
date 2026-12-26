# VPN clients on Dave's desktops: the Mullvad app and his personal
# zerotier networks (the clan's own zt-eu is in the clan inventory).
#
# Leaving a network = dropping it from joinNetworks, nothing else.
# nixpkgs' joinNetworks only ever joins, but clan's zerotier service
# (zt-eu, on every machine) puts `init-zerotier-cleanup-networks` into
# zerotierone's ExecStartPre: it deletes every networks.d/<id>.conf that
# is not in the machine's joinNetworks (all definitions merged: zt-eu's
# e6a1d65b10ba5024, common.nix's home, these) before zerotier-one
# starts, and zerotier-one joins only what networks.d lists. A changed
# list changes the unit's preStart, so the deploy restarts zerotierone
# and the networks are left. Dropped 2026-11-27 as stale:
# 12ac4a1e71b04480 (manu, ACCESS_DENIED), 7c31a21e86f9a75c (lassulus,
# REQUESTING_CONFIGURATION), 363c67c55a553deb (papa) and
# 9bee8941b53da940 (edge city, both NOT_FOUND). machines/nas joins manu
# and papa itself.
{ config, pkgs, lib, ... }:
{
  # mullvad
  services.mullvad-vpn.enable = true;
  # The app's control socket is open to every local user by default; vit has
  # tenants' accounts, and one `mullvad connect` or lockdown reroutes or cuts
  # the whole machine's network.
  # (som turns the app off: machines/som/egress.nix.)
  systemd.services.mullvad-daemon = lib.mkIf config.services.mullvad-vpn.enable {
    environment.MULLVAD_MANAGEMENT_SOCKET_GROUP = "wheel";
  };
  networking.firewall.checkReversePath = "loose";

  services.zerotierone.enable = true;
  services.zerotierone.joinNetworks = [
    "af415e486f4514ce" # home
    "a0cbf4b62a5113d8" # thaiger sprint
  ];
  # The cleanup above is what makes removing an entry leave the network.
  assertions = [
    {
      assertion = lib.any (
        s: lib.hasInfix "init-zerotier-cleanup-networks" (toString s)
      ) (lib.toList (config.systemd.services.zerotierone.serviceConfig.ExecStartPre or [ ]));
      message = "vpn.nix: zerotierone lacks clan's init-zerotier-cleanup-networks; networks removed from joinNetworks would stay joined";
    }
  ];
}
