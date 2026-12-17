/*
  infra-space's root access on every clan machine (wired via the `sshd`
  instance's server extraModules in modules/flake-parts/nixosConfigurations.nix,
  like ../agent-user.nix), and the same kind of access for other fleet
  admins' keys (`extraKeyFiles`; none set today: Agave's tenant joins in
  phase c, docs/agave.md).

  The keys go into root's authorizedKeys.keyFiles, not into the clan
  instance's authorizedKeys: several modules copy root's `keys` list to
  other accounts (som's hermes agents as their adminKeys, bam's
  dave, nas' users), and these identities must reach none of them.
  Nothing reads `keyFiles` but sshd's own /etc/ssh/authorized_keys.d/root
  (which carries both, so hosts whose sshd reads only that file, like vit,
  admit them too) and, by NixOS' default, the initrd sshd: whoever is root
  here can also unlock the disk (clan-unlock from infra-space). The
  extraKeyFiles stay out of the unlocking initrd.
*/
{
  config,
  lib,
  ...
}:
let
  inherit (config.hyper.infraSpace.fleetAccess) keyFile extraKeyFiles;
  keyFiles = [ keyFile ] ++ extraKeyFiles;
in
{
  # A file, not a string: sshd reads keyFiles at eval time, and a file
  # written from a string (writeText) is IFD, which flake check
  # --no-build cannot build.
  options.hyper.infraSpace.fleetAccess.keyFile = lib.mkOption {
    type = lib.types.path;
    default =
      config.clan.core.settings.directory + "/vars/shared/infra-space-ssh/id_ed25519.pub/value";
    defaultText = lib.literalMD "the shared clan var `infra-space-ssh` (./default.nix)";
    description = "The infra-space ssh public key authorized for root here.";
  };
  options.hyper.infraSpace.fleetAccess.extraKeyFiles = lib.mkOption {
    type = lib.types.listOf lib.types.path;
    default = [ ];
    description = "More public key files (public clan vars) authorized for root here the same way, never in the initrd.";
  };

  config = {
    users.users.root.openssh.authorizedKeys.keyFiles = keyFiles;
    # Its default is root's keyFiles: infra-space's key unlocks, extras don't.
    boot.initrd.network.ssh.authorizedKeyFiles = lib.mkDefault (
      lib.subtractLists extraKeyFiles config.users.users.root.openssh.authorizedKeys.keyFiles
    );
  };
}
