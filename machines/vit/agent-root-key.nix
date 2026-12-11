# vit's root key for amy's agent sandboxes, limited to amy's mesh
# addresses (D60).
{ config, lib, ... }:
{
  # sbox (the agent sandbox on amy) binds ~/.ssh/id_ed25519_github1 over
  # ~/.ssh/id_ed25519 (modules/nixos/sbox.nix), so this is the sandbox's
  # default identity. Root here, and only here: vit is the inference box the
  # agent operates (llama-swap, model fetches, freeze post-mortems); the
  # clan-wide `sshd` authorizedKeys stay limited to dave's own keys.
  #
  # NOTE: sshd here reads ONLY /etc/ssh/authorized_keys.d/%u — spaces'
  # modules/nixos/default.nix (in the spaces input) mkForces services.openssh.authorizedKeysFiles
  # to that single path (authorizedKeysInHomedir itself is still true, but
  # its "%h/.ssh/authorized_keys" entry is overridden away). A key
  # hand-appended to /root/.ssh/authorized_keys is silently ignored.
  #
  # The key itself comes from its registry, modules/nixos/users/agent-keys.nix.
  # Its private half is the shared agent-ssh var, installed for the
  # agent account on every machine: from= keeps it to amy's mesh
  # addresses (yggdrasil, both zerotier networks), so only amy's
  # sandboxes get root here (D60; a non-root account is the later step).
  users.users.root.openssh.authorizedKeys.keys =
    let
      readVar = p: lib.trim (builtins.readFile "${config.clan.core.settings.directory}/vars/${p}/value");
      amyAddresses = [
        (readVar "per-machine/amy/yggdrasil/address")
        (readVar "shared/zerotier-ip-amy-zt-eu/ip")
        (readVar "shared/zerotier-ip-amy-zt-home/ip")
      ];
    in
    [
      ''from="${lib.concatStringsSep "," amyAddresses}" ${import ../../modules/nixos/users/agent-keys.nix}''
    ];
}
