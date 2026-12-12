# nix-index's prebuilt database of nixpkgs (nix-community/nix-index-database,
# a weekly release), the full one: every file of every package, so
# nix-locate also finds libraries and headers, not only commands. The
# inputs bump moves it (modules/nixos/infra-space/inputs-bump/pins.json,
# id nix-index-database); its upstream publishes x86_64-linux and
# aarch64-linux, only the former is pinned here.
{ fetchurl }:
let
  version = "2026-11-29-110327";
in
(fetchurl {
  name = "nix-index-database-x86_64-linux";
  url = "https://github.com/nix-community/nix-index-database/releases/download/${version}/index-x86_64-linux";
  hash = "sha256-i8WLcsBbv7v1Lpx1Ml2NJCk/rxt4J7BjTJhKHQL85lA=";
}).overrideAttrs
  {
    # The database holds store paths as data; a fixed-output derivation
    # may not reference them (upstream's default.nix does the same).
    __structuredAttrs = true;
    unsafeDiscardReferences.out = true;
  }
