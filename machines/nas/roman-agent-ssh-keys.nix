# Roman's agents' authorized_keys lines (see ./roman-agent-ssh.nix): on
# his nas account, and in his container slot (./container-slots.nix) once that is live.
{ config, lib }:
let
  readVar = p: lib.trim (builtins.readFile "${config.clan.core.settings.directory}/vars/${p}/value");
  agaveEgress = "2.31.31.53";
in
[
  ''from="${readVar "shared/zerotier-ip-som-zt-eu/ip"}",restrict,pty ${readVar "per-machine/som/hermes-agent-ssh-roman/key.pub"}''
  ''from="${agaveEgress}",restrict,pty ${(import ../../modules/nixos/users/roman-keys.nix).agave}''
]
