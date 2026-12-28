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
    # the watch app "TV pointer": the forearm moves an arrow on the living-room TV
    ../../modules/nixos/tv-remote/pointer/front.nix
  ];
  # The watch app Home Assistant (./pebble-watch.nix): cm-pi's Home Assistant
  # through its public name, as its own non-admin user `pebble-watch`. Its
  # long-lived token, made on cm-pi; deleting the user there shuts the watch out.
  clan.core.vars.generators.pebble-home-assistant = {
    prompts.token = {
      type = "hidden";
      persist = true;
      description = "long-lived access token of the Home Assistant user pebble-watch";
    };
    files.token.restartUnits = [ "pebble-link.service" ];
  };
  hyper.pebbleLink.instances.dave.presets.home-assistant = {
    url = "https://bearhouse.davhau.com";
    pbw = "${inputs.self.legacyPackages.${pkgs.stdenv.hostPlatform.system}.pebble-apps.home-assistant}/home-assistant.pbw";
    tokenFile = config.clan.core.vars.generators.pebble-home-assistant.files.token.path;
  };
  # it carries the watch's voice: never swapped out, like the voice services (./memory-priorities.nix)
  systemd.services.pebble-link.serviceConfig = {
    MemoryMin = "96M";
    MemorySwapMax = 0;
  };
  # a double tap on the watch talks to the voice assistant
  hyper.voiceSophon.watch = {
    enable = true;
    clientUser = "pebble-link";
  };
  hyper.pebbleLink.instances.dave = {
    # the first one: its names are older than the instances
    id = "pebble-link";
    uid = 1239;
    voiceSocket = config.hyper.voiceSophon.watch.socket;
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
