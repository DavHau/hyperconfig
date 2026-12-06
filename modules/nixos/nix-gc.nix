# Nix daemon settings: substituters, sandbox, connection limits, experimental features, free-space limits.
# Also build users, daily store optimisation and distributed builds.
{ pkgs, lib, ... }:
{
  nix.settings = {
    system-features = [
      "kvm"
      "nixos-test"
      "benchmark"
      "big-parallel"
    ];
    trusted-users = [ "root" ];
    substituters = [
      "https://cache.nixos.org/"
      # "https://cache.ngi0.nixos.org/"
    ];
    trusted-public-keys = [
      "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY="
      # "cache.ngi0.nixos.org-1:KqH5CBLNSyX184S9BKZJo1LxrxJ9ltnY2uAs5c/f1MA="
    ];
    sandbox = "relaxed";
    http2 = true;
    http-connections = 200;
    builders-use-substitutes = true;
    experimental-features = [ "nix-command" "flakes" "impure-derivations" "recursive-nix" ];
    log-lines = 25;
    min-free = 10 * 1000 * 1000 * 1000;
    max-free = 20 * 1000 * 1000 * 1000;
  };
  nix.nrBuildUsers = 100;
  # Hourly re-hashed the whole store (minutes of CPU, GBs of reads) each run.
  nix.optimise.dates = [ "daily" ];
  nix.distributedBuilds = true;
}
