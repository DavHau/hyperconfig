/*
  Shared age identity for sandboxes.

  One age keypair, generated once via clan vars (share = true) and deployed
  to every machine importing this module (via dave.nix).
  The identity file is readable by the `sbox-age` group: Dave's own
  accounts (normal users in wheel: dave, grmpf on amy) and,
  where it exists, the fleet `agent` account (./agent-user.nix), as for
  the provider keys (./provider-keys.nix); sbox mounts it read-only into
  the sandbox at ~/.config/age/identities.
  Not "users": on som and vit that is every tenant account too (spaces
  slots, ssh logins), who must not hold Dave's sandbox key
  (security-audit 2026-12-20).
*/
{ config, lib, pkgs, ... }:
let
  identity = config.clan.core.vars.generators.sbox-age.files.identity;
  readers = lib.attrNames (lib.filterAttrs
    (_: u: u.isNormalUser && lib.elem "wheel" u.extraGroups) config.users.users)
    ++ lib.optional (config.users.users ? agent) "agent";
in
{
  users.groups.sbox-age.members = readers;

  clan.core.vars.generators.sbox-age = {
    share = true;
    files.identity = {
      secret = true;
      group = "sbox-age";
      mode = "0440";
    };
    runtimeInputs = [ pkgs.age ];
    script = ''
      age-keygen > "$out"/identity
    '';
  };

  programs.sbox.bindReadOnly.${identity.path}.to = "$HOME/.config/age/identities";
}
