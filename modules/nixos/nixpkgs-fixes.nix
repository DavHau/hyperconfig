# Build fixes for packages the current nixpkgs-unstable ships broken, until
# nixpkgs has them (security fixes: ./security-fixes.nix). On every machine
# but the installer (./common.nix), in every space's guest
# (./spaces/host.nix), whose nixpkgs is evaluated without the host's
# overlays, and in the checks ../../flake.nix defines (`checkPkgs`). Each
# fix applies only while its condition holds, so a bump past it needs no
# edit here; delete an entry once it no longer applies.
{ ... }:
{
  nixpkgs.overlays = [
    (
      final: prev:
      let
        inherit (prev) lib;
        shadercFlag = lib.cmakeFeature "GGML_VULKAN_SHADERC_SOURCE_DIR" (
          toString (final.callPackage ../../pkgs/ggml-shaderc-sources { })
        );
      in
      {
        # python 3.14.11's Doc/conf.py names its search scorer relative to
        # Doc/, nixpkgs' sphinx hook builds from the source root
        # (https://github.com/NixOS/nixpkgs/issues/607229). `doc` is only a
        # passthru: python itself is not rebuilt. In every system path with
        # python3 in it (NixOS installs `doc` outputs).
        python314 =
          if prev.python314.version == "3.14.11" then
            prev.python314.overrideAttrs (old: {
              passthru = old.passthru // {
                doc = old.passthru.doc.overrideAttrs {
                  preBuildSphinx = ''
                    [ -e tools ] || ln -s Doc/tools tools
                  '';
                };
              };
            })
          else
            prev.python314;

        # These two pin flit_core<4, nixpkgs' flit-core is 4.x
        # (https://github.com/NixOS/nixpkgs/issues/607150). marshmallow 3 is
        # made by platformio's own override of marshmallow 4, which itself
        # builds with flit-core 4 and stays as it is.
        pythonPackagesExtensions = prev.pythonPackagesExtensions ++ [
          (
            pyFinal: pyPrev:
            lib.optionalAttrs (pyPrev ? flit-core_3) {
              marshmallow = pyPrev.marshmallow // {
                overridePythonAttrs =
                  f:
                  (pyPrev.marshmallow.overridePythonAttrs f).overridePythonAttrs (
                    old:
                    lib.optionalAttrs (lib.versionOlder old.version "4") {
                      build-system = [ pyFinal.flit-core_3 ];
                    }
                  );
              };
              webargs =
                if pyPrev.webargs.version == "8.7.1" then
                  pyPrev.webargs.overridePythonAttrs { build-system = [ pyFinal.flit-core_3 ]; }
                else
                  pyPrev.webargs;
            }
            // {
              # mupdf 1.28.5's bindings generator reads clang's Python
              # bindings as they were before clang 22; nixpkgs has 23. Only
              # the mupdf pymupdf builds for itself has bindings.
              pymupdf =
                if prev.mupdf.version == "1.28.5" then
                  pyPrev.pymupdf.override {
                    mupdf = final.mupdf.overrideAttrs (old: {
                      postPatch = old.postPatch + ''
                        cat ${./nixpkgs-fixes/mupdf-clang-cindex.py} >> scripts/wrap/state.py
                      '';
                    });
                  }
                else
                  pyPrev.pymupdf;
            }
            # The CUDA wheels' own version is `2.15.0+cu132`, which nixpkgs'
            # new metadata check does not take for its 2.15.0.
            //
              lib.mapAttrs
                (
                  name: version:
                  if pyPrev.${name}.version == version then
                    pyPrev.${name}.overridePythonAttrs { dontCheckPythonMetadata = true; }
                  else
                    pyPrev.${name}
                )
                {
                  torch-bin = "2.15.0";
                  torchaudio-bin = "2.11.1";
                }
          )
        ];

        # nixpkgs' new pythonMetadataCheckPhase wants pname to be the Python
        # project's name.
        # https://github.com/NixOS/nixpkgs/pull/607276
        deluge =
          if prev.deluge.pname == "deluge-gtk" then
            prev.deluge.overridePythonAttrs { pname = "deluge"; }
          else
            prev.deluge;
        # https://github.com/NixOS/nixpkgs/pull/607165
        ranger =
          if prev.ranger.pname == "ranger" then
            prev.ranger.overridePythonAttrs { pname = "ranger-fm"; }
          else
            prev.ranger;
        # The project is proton-vpn-gtk-app:
        # https://github.com/NixOS/nixpkgs/pull/607213
        proton-vpn =
          if prev.proton-vpn.version == "4.22.0" then
            prev.proton-vpn.overrideAttrs { dontCheckPythonMetadata = true; }
          else
            prev.proton-vpn;
        # python3Packages.uefi-firmware (checked under that name) renamed
        # for the application; binwalk's dependency.
        uefi-firmware-parser =
          if prev.uefi-firmware-parser.version == "1.17" then
            prev.uefi-firmware-parser.overrideAttrs { dontCheckPythonMetadata = true; }
          else
            prev.uefi-firmware-parser;

        # clang 23: https://github.com/NixOS/nixpkgs/pull/607236 (merged
        # 2026-12-25, not in nixpkgs-unstable yet), its two upstream patches.
        # For unar (unblob, REA's tools).
        gnustep-base =
          if prev.gnustep-base.version == "1.29.0" && lib.length prev.gnustep-base.patches == 4 then
            prev.gnustep-base.overrideAttrs (old: {
              patches = old.patches ++ [
                (final.fetchpatch {
                  url = "https://github.com/gnustep/libs-base/commit/bace6f54fd5fb882cb3adc79c87cc82d5c6d9c70.patch";
                  hash = "sha256-+dYOpMulyB2A4O2yILrE0EhrerEmhmN1jY4xwgdxcYo=";
                })
                (final.fetchpatch {
                  url = "https://github.com/gnustep/libs-base/commit/4a61eee44f537e5f83f68d447c29a6e5b6e40fdc.patch";
                  hash = "sha256-f3v4JxHnUnIoyfecXx4B051OKyWXLLpHrUZbP9N4WYI=";
                })
              ];
            })
          else
            prev.gnustep-base;

        # vmTools' initrd copies kmod but not the zlib it links since
        # nixpkgs c6886d43, so insmod dies and no disk image builds (the VM
        # tests with useBootLoader). Its modules are .ko.xz: a kmod without
        # zlib does. For vmTools only.
        vmTools =
          if prev.kmod.version == "34.2" then
            prev.vmTools.override {
              kmod = prev.kmod.overrideAttrs (old: {
                mesonFlags = old.mesonFlags ++ [ (lib.mesonEnable "zlib" false) ];
              });
            }
          else
            prev.vmTools;

        # The Vulkan backend of these llama.cpp versions downloads Shaderc in
        # its build (../../pkgs/ggml-shaderc-sources):
        # https://github.com/NixOS/nixpkgs/pull/606755
        ollama-vulkan =
          if prev.ollama-vulkan.version == "0.40.25" then
            prev.ollama-vulkan.overrideAttrs (old: {
              nativeBuildInputs = old.nativeBuildInputs ++ [ final.python3 ];
              cmakeFlags = (old.cmakeFlags or [ ]) ++ [ shadercFlag ];
            })
          else
            prev.ollama-vulkan;
        # https://github.com/NixOS/nixpkgs/pull/605331. Only a build with
        # `vulkanSupport` (an `.override` of this) changes.
        llama-cpp =
          if prev.llama-cpp.version == "1.2.0" then
            prev.llama-cpp.overrideAttrs (
              old:
              let
                vulkan = lib.elem (lib.cmakeBool "GGML_VULKAN" true) old.cmakeFlags;
              in
              {
                nativeBuildInputs = old.nativeBuildInputs ++ lib.optional vulkan final.python3;
                cmakeFlags = old.cmakeFlags ++ lib.optional vulkan shadercFlag;
              }
            )
          else
            prev.llama-cpp;
      }
    )
  ];
}
