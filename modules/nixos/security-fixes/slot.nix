# The package security fixes (./overlays.nix) for a system with a nixpkgs of
# its own: a container slot (part of nixosModules.slot,
# ../../flake-parts/slot-module.nix).
#
# No overlay: a patch or version bump made for our nixpkgs may not build on
# another one, and whatever builds with the program would be rebuilt too.
# Instead, where the system or a user installs a program older than ours
# (environment.systemPackages, users.users.<name>.packages), our build is
# installed: from the nixpkgs this repo is locked to, also when the owner lets
# our nixpkgs input follow theirs. While that is the build the slot's host
# runs, it is in the store already; otherwise it is compiled.
# A program as new as ours stays, and a system without one doesn't even fetch
# our nixpkgs.
#
# Not reached, the owner's nixpkgs has to bring the fix: what is in `leftOut`,
# programs wrapped under another name or without a version (`vim.customize`),
# the PATH of services, `nix profile`, home-manager, and anything not for
# x86_64-linux with glibc.
#
# It must never stop an owner's rebuild: `fix` looks only at derivations with
# a name, and `key` lets the module be imported twice. One limit: an owner
# who declares environment.systemPackages again with an `apply` gets
# "already declared".
#
# Only programs people run, and only fixes that raise the version (it is all
# that is compared). Each package of ./overlays.nix is in one of the two
# lists here; the test (./slot-test.nix) says when one is missing or left over.
#
# A slot gets this when its owner updates their hyperconfig input and
# rebuilds. Off: `containerSlot.securityFixes = false`.
let
  programs = [ "vim" ];
  # Fixed for the fleet, not here: name = reason.
  leftOut = {
    vim-full = "no machine of ours installs it, so nothing shows that it builds";
  };
in
{
  inherit programs leftOut;

  module =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      lock = lib.importJSON ../../../flake.lock;
      nixpkgs = lock.nodes.${lock.nodes.${lock.root}.inputs.nixpkgs}.locked;
      ours = import (builtins.fetchTree nixpkgs) {
        system = "x86_64-linux";
        config = { };
        overlays = import ./overlays.nix;
      };

      inherit (pkgs.stdenv) buildPlatform hostPlatform;
      on =
        config.containerSlot.securityFixes
        && hostPlatform.system == "x86_64-linux"
        && hostPlatform.isGnu
        && lib.systems.equals buildPlatform hostPlatform;

      fix =
        p:
        let
          name = lib.getName p;
          version = lib.getVersion p;
          target = p.stdenv.hostPlatform or hostPlatform;
          new = ours.${name};
          # `vim.xxd`: that output of ours
          picked = if p.outputSpecified or false then new.${p.outputName} or p else new;
        in
        if
          on
          # a store path as a string is a package too
          && lib.isDerivation p
          && (p ? pname || p ? name)
          && lib.elem name programs
          && lib.isString version
          && version != ""
          && target.system == "x86_64-linux"
          && target.isGnu
          && !target.isStatic
          && lib.versionOlder version new.version
        then
          # hiPrio and lowPrio stay
          if p ? meta.priority then lib.setPrio p.meta.priority picked else picked
        else
          p;
    in
    {
      _file = ./slot.nix;
      key = "hyperconfig-slot-security-fixes";

      options = {
        containerSlot.securityFixes = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = "Install hyperconfig's build of a program with a known hole (${lib.concatStringsSep ", " programs}) where this system or a user installs an older version. It has nixpkgs' default build options, not your overrides.";
        };

        environment.systemPackages = lib.mkOption { apply = map fix; };
        users.users = lib.mkOption {
          type = lib.types.attrsOf (
            lib.types.submodule { options.packages = lib.mkOption { apply = map fix; }; }
          );
        };
      };
    };
}
