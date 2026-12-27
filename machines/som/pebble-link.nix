# Dave's Pebble Time 2, controlled by the infra agent through his phone
# (../../modules/nixos/pebble-link); what is on it: ./pebble-watch.nix.
{ config, inputs, pkgs, ... }:
let
  net = import ../../home-networks/sites.nix;
in
{
  imports = [
    ../../modules/nixos/pebble-link
    # the watch app TV Mouse reaches its relay on cm-pi through som
    ../../modules/nixos/tv-remote/mouse-front.nix
  ];
  # a double tap on the watch talks to the voice assistant
  hyper.voiceSophon.watch = {
    enable = true;
    clientUser = "pebble-link";
  };
  hyper.pebbleLink = {
    voiceSocket = config.hyper.voiceSophon.watch.socket;
    enable = true;
    host = "watch.davhau.com";
    watch = inputs.self.packages.${pkgs.stdenv.hostPlatform.system}.pebble-watch;
    # the shared key android-app-signing (services.hyperhermes.androidApps)
    release.signer = "60a9ce2b0eac5c7c05b5cfc03ef135c41cab6c36c0b84a55ed36ad22d6f19eb4";
    # root's key, paired with the phone by hand; the phone is in the ZeroTier network or at home.
    adb.key = "/root/.android/adbkey";
    adb.networks = [
      net.zerotier.ipv4.subnet
      net.sites.home.lan.ipv4
    ];
  };
}
