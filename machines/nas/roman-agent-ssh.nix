# Roman's hermes agent (agent roman on som, ../som/roman-pq-ssh.nix: `ssh
# nas` there, post-quantum key exchange only, nas's host key pinned) logs
# in to Roman's own account here with its own key (clan var
# hermes-agent-ssh-roman). Only from som's zt-eu address, and `restrict`
# (no port/agent/X11 forwarding, so no ssh relay into the casa LAN through
# nas; a pty kept for a shell). A shell here still reaches that LAN, as
# roman's root on its router (../som/roman-pq-ssh.nix) already does.
#
# Roman's hosted Agave instance (its tenant user's own key, made inside the
# instance; only the public key is here) logs in the same way over the
# internet (nas.bruch-bu.de, the casa router forwards tcp/22), only from
# the Agave host's egress address (agave-app-01,
# ../../modules/nixos/spaces/geninf-space.nix).
# The key lines: ./roman-agent-ssh-keys.nix (also his container slot's,
# ./container-slots.nix).
{ config, lib, ... }:
{
  users.users.roman.openssh.authorizedKeys.keys = import ./roman-agent-ssh-keys.nix { inherit config lib; };
}
