/*
  Root for Dave's Agave (docs/agave.md, "Two deployers"; Dave's go of
  2026-12-17), through its tunnel only. Imported by ./agave-tunnel.nix,
  so on every machine that has the tunnel.

  - Agave's tenant ssh key (som's var space-agave-fleet-tenant-ssh,
    public half from the repo, or `keyFile` in tests) is authorized for
    root as `from="127.0.0.1,::1"`: the tunnel's forward arrives at this
    sshd from localhost (agave-tunnel's `localhost:22`), which no other
    path to it does. Through ./infra-space/fleet-access.nix's
    extraKeyFiles: root's own key file, never the initrd's (no disk
    unlock) and never copied to other accounts.
  - Every sshd login from localhost is key-only: the tunnel makes Agave's
    container (its agent's code too) a localhost client of every machine,
    and an account that takes a password elsewhere (Roman's on nas, its
    `Match User` there) must not take one from it. sshd keeps the first
    value it reads for a keyword, so the `Match Address` block comes
    before every other Match block (after the global lines, mkOrder 0),
    ends in `Match all`, and changes nothing for any other address.
*/
{
  config,
  lib,
  inputs,
  ...
}:
let
  cfg = config.hyper.agaveRootAccess;
  fromRepo =
    let
      v = inputs.clan-core.clanLib.getPublicValue {
        flake = config.clan.core.settings.directory;
        machine = "som";
        generator = "space-agave-fleet-tenant-ssh";
        file = "id_ed25519.pub";
        default = null;
      };
    in
    if v == null then null else lib.trim v;
in
{
  options.hyper.agaveRootAccess.key = lib.mkOption {
    type = lib.types.nullOr lib.types.str;
    default = if inputs ? clan-core && config ? clan then fromRepo else null;
    defaultText = lib.literalMD "som's var space-agave-fleet-tenant-ssh (public half), null before it exists";
    description = "Agave's tenant public key, authorized for root from localhost only (the tunnel).";
  };

  config = {
    # toFile, not writeText: sshd's keyFiles are read at eval time, and a
    # derivation there would be import-from-derivation
    hyper.infraSpace.fleetAccess.extraKeyFiles = lib.optional (cfg.key != null) (
      builtins.toFile "agave-fleet-tenant.pub" ''from="127.0.0.1,::1" ${cfg.key}''
    );
    services.openssh.extraConfig = lib.mkOrder 600 ''
      Match Address 127.0.0.1,::1
        PasswordAuthentication no
        KbdInteractiveAuthentication no
      Match all
    '';
  };
}
