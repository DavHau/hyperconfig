# The ssh client's keepalive default, a last `Host *` block in
# /etc/ssh/ssh_config (nixosModules.ssh-keepalive) with ServerAliveInterval
# 15 and ServerAliveCountMax 4, so a connection over a link that died (network
# switch, NAT timeout, a peer gone) ends within about a minute instead of
# hanging until TCP gives up.
#
# Appended with lib.mkAfter: ssh takes the first value it finds for each
# option, so every earlier Host/Match block that sets its own
# ServerAlive* (or a `-o` on the command line, or ~/.ssh/config) still
# wins; this only fills in where nothing else did. Imported by the slot
# guests (./slot) and the local container (./local-container/guest.nix);
# hyperconfig imports it on every machine and container it builds.
{ lib, ... }:
{
  _file = ./ssh-keepalive.nix;

  programs.ssh.extraConfig = lib.mkAfter ''

    # Keepalive default (ssh-keepalive.nix); first match wins, so this
    # only fills in for hosts no block above configures.
    Host *
      ServerAliveInterval 15
      ServerAliveCountMax 4
  '';
}
