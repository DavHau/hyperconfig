# clan-core's wifi service writes the NetworkManager env file with the
# wifi SSID and PSK (/run/secrets/NetworkManager/wifi-secrets-<instance>)
# under the default umask: mode 644, readable by every local user and
# service (found 2026-12-13 on cm-pi). Only NetworkManager-ensure-profiles
# (root) reads it. Create it 0600 instead: drop a stale copy first (the
# script truncates in place, which keeps the old mode), then umask 077.
# Imported by the wifi-home instance (modules/flake-parts/nixosConfigurations.nix).
{ pkgs, ... }:
let
  instance = "wifi-home";
in
{
  systemd.services."NetworkManager-setup-secrets-${instance}".serviceConfig = {
    UMask = "0077";
    ExecStartPre = [ "${pkgs.coreutils}/bin/rm -f /run/secrets/NetworkManager/wifi-secrets-${instance}" ];
  };
}
