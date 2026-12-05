# Roman's hermes agent (agent roman on som, ../som/roman-pq-ssh.nix: `ssh
# nas` there, post-quantum key exchange only, nas's host key pinned) logs
# in to Roman's own account here with its own key (clan var
# hermes-agent-ssh-roman). Only from som's zt-eu address, and `restrict`
# (no port/agent/X11 forwarding, so no ssh relay into the casa LAN through
# nas; a pty kept for a shell). A shell here still reaches that LAN, as
# roman's root on its router (../som/roman-pq-ssh.nix) already does.
{ config, lib, ... }:
let
  readVar = p: lib.trim (builtins.readFile "${config.clan.core.settings.directory}/vars/${p}/value");
in
{
  users.users.roman.openssh.authorizedKeys.keys = [
    ''from="${readVar "shared/zerotier-ip-som-zt-eu/ip"}",restrict,pty ${readVar "per-machine/som/hermes-agent-ssh-roman/key.pub"}''
  ];
}
