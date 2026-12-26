# Dave's Pebble Time 2, controlled by the infra agent through his phone
# (../../modules/nixos/pebble-link); what is on it: ./pebble-watch.nix.
{ inputs, pkgs, ... }:
{
  imports = [ ../../modules/nixos/pebble-link ];
  hyper.pebbleLink = {
    enable = true;
    host = "watch.davhau.com";
    watch = inputs.self.packages.${pkgs.stdenv.hostPlatform.system}.pebble-watch;
  };
}
