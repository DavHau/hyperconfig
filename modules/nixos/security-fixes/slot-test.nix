# checks.x86_64-linux.slot-security-fixes: what nixosModules.slot does to a
# system with a nixpkgs of its own (./slot.nix).
#   - an older vim there, one that doesn't even build, is installed as the
#     fleet's fixed build, for the system and for a user, and it runs;
#   - a newer or customised one, vim plugins, and a system without vim stay
#     as they are;
#   - nothing in a package list and no second import stops the evaluation;
#   - the switch, priorities and nixpkgs' read-only module work;
#   - the lists in ./slot.nix match ./overlays.nix.
{
  pkgs,
  # nixosModules.slot
  slot,
  # a fleet machine's pkgs
  fleet,
}:
let
  inherit (pkgs) lib;
  fixes = import ./slot.nix;

  # The owner's nixpkgs, with vim at another version and broken.
  ownerPkgs =
    version:
    import pkgs.path {
      inherit (pkgs.stdenv.hostPlatform) system;
      overlays = [
        (_: prev: {
          vim = prev.vim.overrideAttrs {
            inherit version;
            postPatch = "echo does not build; exit 1";
          };
        })
      ];
    };
  old = ownerPkgs "9.2.1";
  new = ownerPkgs "99";

  system =
    p: modules:
    import (pkgs.path + "/nixos/lib/eval-config.nix") {
      system = null;
      modules = [
        slot
        {
          nixpkgs.pkgs = p;
          system.stateVersion = "25.11";
        }
      ]
      ++ modules;
    };
  withVim = {
    programs.vim.enable = true;
  };
  off = {
    containerSlot.securityFixes = false;
  };
  user = {
    users.users.u = {
      isNormalUser = true;
      packages = [ old.vim ];
    };
  };
  paths = map (p: p.outPath);
  has = p: nixos: lib.elem p.outPath (paths nixos.config.environment.systemPackages);
  unchanged =
    p: modules:
    let
      toplevel = m: (system p m).config.system.build.toplevel.drvPath;
    in
    toplevel modules == toplevel (modules ++ [ off ]);

  fixed = system old [ withVim ];
  customised = old.vim.customize {
    name = "vim";
    vimrcConfig.customRC = "set number";
  };
  overlayNames = lib.unique (
    lib.concatMap (o: lib.attrNames (o fleet fleet)) (import ./overlays.nix)
  );
  listed = fixes.programs ++ lib.attrNames fixes.leftOut;

  hasVim = lib.elem "vim" fixes.programs;
  # Only while ./overlays.nix fixes vim.
  vimTests = {
    "an older vim becomes the fleet's build" = has fleet.vim fixed && !has old.vim fixed;
    "a user's older vim becomes the fleet's build" =
      paths (system old [ user ]).config.users.users.u.packages == [ fleet.vim.outPath ];
    "a single output stays a single output" = has fleet.vim.xxd (
      system old [ { environment.systemPackages = [ old.vim.xxd ]; } ]
    );
    "a priority stays" =
      lib.any (p: p.outPath == fleet.vim.outPath && p.meta.priority or 5 == -10)
        (system old [ { environment.systemPackages = [ (lib.hiPrio old.vim) ]; } ])
        .config.environment.systemPackages;
    "works with nixpkgs' read-only module" = has fleet.vim (
      system old [
        withVim
        (pkgs.path + "/nixos/modules/misc/nixpkgs/read-only.nix")
      ]
    );
    "works when the slot module is imported twice" = has fleet.vim (
      system old [
        withVim
        { imports = [ slot ]; }
      ]
    );
  };

  tests = {
    "a newer vim stays" = has new.vim (system new [ withVim ]);
    "a customised vim stays" = has customised (
      system old [ { environment.systemPackages = [ customised ]; } ]
    );
    "a vim for another platform stays" =
      let
        foreign = [
          old.pkgsCross.aarch64-multiplatform.vim
          old.pkgsStatic.vim
          old.pkgsi686Linux.vim
        ];
        nixos = system old [ { environment.systemPackages = foreign; } ];
      in
      lib.all (p: has p nixos) foreign;
    "strings and nameless or versionless packages stay" =
      let
        odd = [
          "${old.hello}"
          (removeAttrs old.hello [
            "name"
            "pname"
          ])
          (old.vim // { version = null; })
        ];
      in
      unchanged old [
        {
          environment.systemPackages = odd;
          users.users.u = {
            isNormalUser = true;
            packages = odd;
          };
        }
      ];
    "a system without vim does not change" = unchanged old [ ];
    "nor one with neovim and a plugin" = unchanged old [
      {
        programs.neovim = {
          enable = true;
          configure.packages.p.start = [ old.vimPlugins.vim-fugitive ];
        };
      }
    ];
    "switched off, the owner's vim stays" = has old.vim (
      system old [
        withVim
        off
      ]
    );
    "every package of overlays.nix is in slot.nix's programs or leftOut" =
      lib.subtractLists listed overlayNames == [ ];
    "slot.nix lists nothing overlays.nix no longer fixes" =
      lib.subtractLists overlayNames listed == [ ];
  };
  failed = lib.attrNames (lib.filterAttrs (_: ok: !ok) (tests // lib.optionalAttrs hasVim vimTests));
in
assert lib.assertMsg (failed == [ ]) "slot-security-fixes: ${lib.concatStringsSep "; " failed}";
pkgs.runCommand "slot-security-fixes" { } ''
  touch $out
  ${lib.optionalString hasVim ''
    ${fixed.config.system.path}/bin/vim --version >$out
    ${fleet.vim}/bin/vim --version | cmp - $out
  ''}
''
