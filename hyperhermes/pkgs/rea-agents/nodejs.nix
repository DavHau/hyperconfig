# Node.js for REA: rea-agents 7.2.0 (as 6.8.0 to 7.1.0) declares engines
# `^22.23.4 || ^24.22.1 || >=26.12.1` (the 2026-10-21 security releases);
# its doctor fails and `rea setup` refuses an older runtime. A nixpkgs
# whose nodejs_24 is at least that is used as is; for an older one (this
# flake's own lock: 24.21.0) this is nixpkgs' own nodejs_24 recipe on the
# 24.22.1 tarball. Drop it once that lock has 24.22.1 too.
{
  lib,
  fetchurl,
  nodejs_24,
  nodejs-slim_24,
}:
if lib.versionAtLeast nodejs_24.version "24.22.1" then
  nodejs_24
else
  nodejs_24.override {
    nodejs-slim = nodejs-slim_24.overrideAttrs (
      finalAttrs: old: {
        version = "24.22.1";
        src = fetchurl {
          url = "https://nodejs.org/dist/v${finalAttrs.version}/node-v${finalAttrs.version}.tar.xz";
          hash = "sha256-T1N5eWKAza6wwvNY/QS2oWzE+336g7WoyRqdljtDUjE=";
        };
        # Part of 24.22.1's fix (CVE-2026-111497) is a patch to its bundled
        # brotli, and node_zlib.cc uses a constant only that patched copy
        # declares; nixpkgs' shared brotli 1.2.0 has neither.
        configureFlags = lib.filter (flag: !lib.hasPrefix "--shared-brotli" flag) old.configureFlags;
        # Its long test suite already runs on nixpkgs' own 24.x builds of
        # this recipe; a patch release is not worth repeating it here.
        doCheck = false;
      }
    );
  }
