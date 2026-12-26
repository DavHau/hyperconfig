# Overlay: the kernels of a pinned newer nixpkgs (flake input
# `nixpkgs-kernel`), only while they are newer than the fleet nixpkgs'
# point release of the same series; otherwise nixpkgs' own is used as is,
# so a nixpkgs bump is never held back. Only the kernel moves: ZFS, NVIDIA
# and every other out-of-tree module keep the fleet nixpkgs' source and
# version, matching their userland, compiled with the kernel's own compiler
# (kernelModuleMakeFlags); the NVIDIA userland uses the fleet's stdenv
# (kernelPackagesExtensions below).
#
# 6.18.71 / 7.3.11: CVE-2026-146388, CVE-2026-146294, CVE-2026-157615,
# CVE-2026-146299, CVE-2026-157519, CVE-2026-157697
# (local: use-after-free, missing permission checks).
#
# The nightly bump moves the pin when it brings a newer kernel
# (`nixpkgs-bump-kernel`, ../infra-space/nixpkgs-bump/kernel.sh), so a stuck
# nixpkgs channel never holds a kernel back; ../infra-space/patch-watch.nix
# alarms when a host lags anyway. A no-op once nixpkgs has these versions or
# newer.
nixpkgs-kernel: final: prev:
let
  inherit (prev) lib;
  inherit (prev.stdenv) buildPlatform hostPlatform;
  newer = lib.importJSON "${nixpkgs-kernel}/pkgs/os-specific/linux/kernel/kernels-org.json";

  pick =
    branch: old:
    let
      inherit (newer.${branch}) version hash;
    in
    if !(newer ? ${branch}) || lib.versionAtLeast old.version version then
      old
    else if lib.systems.equals buildPlatform hostPlatform then
      # The cached build.
      nixpkgs-kernel.legacyPackages.${hostPlatform.system}.linuxKernel.kernels.${
        "linux_" + lib.replaceStrings [ "." ] [ "_" ] branch
      }
    else
      # Cross (cm-pi): nothing is cached, so only the source moves and the
      # cross toolchain stays the fleet's.
      old.override {
        argsOverride = {
          inherit version;
          modDirVersion = lib.versions.pad 3 version;
          src = prev.fetchurl {
            url = "mirror://kernel/linux/kernel/v${lib.versions.major version}.x/linux-${version}.tar.xz";
            inherit hash;
          };
        };
      };
in
{
  # packagesFor takes `stdenv` from the kernel. With the pinned nixpkgs' one,
  # the NVIDIA userland would link its glibc, and its unfree check would
  # ignore the fleet's config. Same as before for kernels built with
  # the default stdenv; clang ones keep theirs.
  kernelPackagesExtensions = prev.kernelPackagesExtensions ++ [
    (_: super: {
      stdenv = if super.stdenv.cc.isClang then super.stdenv else final.stdenv;
    })
  ];

  # linux-kernels.nix takes `kernels` from the final package set, so
  # linuxPackages, linuxKernel.packages.* and their modules follow.
  linuxKernel = prev.linuxKernel // {
    kernels =
      prev.linuxKernel.kernels
      # A series nixpkgs has dropped stays dropped.
      # Every series, so the next one a machine moves to is covered too.
      // builtins.intersectAttrs prev.linuxKernel.kernels (
        lib.mapAttrs' (
          branch: _:
          let
            name = "linux_" + lib.replaceStrings [ "." ] [ "_" ] branch;
          in
          lib.nameValuePair name (pick branch prev.linuxKernel.kernels.${name})
        ) (removeAttrs newer [ "testing" ])
      );
  };
}
