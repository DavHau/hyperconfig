# The global flake registry (NixOS/flake-registry) as a store file, for
# nix.settings.flake-registry: the indirect names (`templates`,
# `home-manager`, `flake-utils`, ...) keep resolving with no download, so
# a cold nix cache needs no DNS. The inputs bump moves it
# (modules/nixos/infra-space/inputs-bump/pins.json, id flake-registry).
{ fetchurl }:
let
  rev = "0cf23bb0dd27be8fbdc859dc75b93eb09fe0ff94";
in
fetchurl {
  name = "flake-registry.json";
  url = "https://raw.githubusercontent.com/NixOS/flake-registry/${rev}/flake-registry.json";
  hash = "sha256-l4oovRTAdtR/18Ng94ylCyIvbFWhWSCNwtc8ulkwFZA=";
}
