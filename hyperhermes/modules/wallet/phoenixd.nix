# phoenixd 0.9.3 segfaults in ld.so (dl_main) before main: autoPatchelfHook
# runs patchelf 0.19.2 as --set-interpreter, then --set-rpath, and 0.19.2
# then lays out a read-only LOAD segment over the one holding .dynamic, so
# ld.so faults writing DT_DEBUG (https://github.com/NixOS/patchelf/issues/674,
# tracking https://github.com/NixOS/nixpkgs/issues/577387). The upstream fix
# (https://github.com/NixOS/patchelf/pull/672) is in patchelf 0.19.3.
# Same workaround nixpkgs applies to other autoPatchelfHook users (rgp,
# cudaPackages): patch with patchelf 0.15.2, for a pkgs.patchelf from 0.18.0
# to 0.19.2 (this flake's own nixpkgs lock); plain pkgs.phoenixd works on
# every other. Once this flake's lock has 0.19.3 too, default
# services.hyperhermes.wallet.package to pkgs.phoenixd and delete this file.
pkgs:
if
  pkgs.lib.versionOlder pkgs.patchelf.version "0.18"
  || pkgs.lib.versionAtLeast pkgs.patchelf.version "0.19.3"
then
  pkgs.phoenixd
else
  pkgs.phoenixd.overrideAttrs (old: {
    nativeBuildInputs = [
      (pkgs.patchelf.overrideAttrs (
        finalAttrs: _: {
          version = "0.15.2";
          src = pkgs.fetchurl {
            url = "https://github.com/NixOS/patchelf/releases/download/${finalAttrs.version}/patchelf-${finalAttrs.version}.tar.bz2";
            hash = "sha256-F3RfVkFZyOIo/EEtplogSLhGxLa0Igt3y/IkFuAvLXw=";
          };
        }
      ))
    ]
    ++ old.nativeBuildInputs;
  })
