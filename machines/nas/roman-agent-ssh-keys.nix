# Roman's agents' authorized_keys lines (see ./roman-agent-ssh.nix): on
# his nas account, and in his container slot (./container-slots.nix) once that is live.
{ config, lib }:
let
  readVar = p: lib.trim (builtins.readFile "${config.clan.core.settings.directory}/vars/${p}/value");
  agaveEgress = "2.31.31.53";
  romanKeys = import ../../modules/nixos/users/roman-keys.nix;
in
[
  ''from="${readVar "shared/zerotier-ip-som-zt-eu/ip"}",restrict,pty ${readVar "per-machine/som/hermes-agent-ssh-roman/key.pub"}''
  ''from="${agaveEgress}",restrict,pty ${romanKeys.agave}''
]
# His self-hosted Agave: no address of its own (Mullvad egress), so it comes
# through its tunnel into the slot and logs in from the slot's own loopback.
++ lib.optional (romanKeys.agave-roman-nas != null) ''from="127.0.0.1,::1",restrict,pty ${romanKeys.agave-roman-nas}''
