# checks.x86_64-linux.chromium-webgpu: amy's Chromium starts with the
# flag that gives WebGPU a real GPU adapter (./packages.nix: Chromium's
# Vulkan backend). Cheap: greps the wrapper script, builds no browser
# (the override only rewrites the wrapper). The behaviour itself (adapter
# in page and worker, canvas frames on screen) needs the real GPU and was
# measured on amy, see the comment in ./packages.nix.
{ pkgs, amy }:
let
  inherit (pkgs) lib;
  chromiums = builtins.filter (p: (p.pname or "") == "chromium") amy.config.environment.systemPackages;
in
assert lib.assertMsg (lib.length chromiums == 1) "chromium-webgpu: expected one chromium on amy, got ${toString (lib.length chromiums)}";
pkgs.runCommand "chromium-webgpu-check" { } ''
  w=${lib.head chromiums}/bin/chromium
  grep -q -- '--enable-features=Vulkan' "$w" || { echo "no --enable-features=Vulkan in $w"; exit 1; }
  echo ok > $out
''
