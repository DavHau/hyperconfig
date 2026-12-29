{lib, inputs, ...}: {
  imports = [
    inputs.srvos.nixosModules.mixins-cloud-init
    ../../modules/nixos/common-tools.nix
    ../../modules/nixos/sbox.nix
    ../../modules/nixos/common.nix
    ../../modules/nixos/dyndns-porkbun.nix
    ../../modules/nixos/nix-gc-server.nix
    ../../modules/nixos/monitoring-grafana-sso.nix
    ../../modules/nixos/wyoming-local-speech/voices-sso.nix
    # ntfy and the voice unlock app's front (../../modules/nixos/voice-gateway).
    ../../modules/nixos/voice-gateway/edi.nix
    ./reverse-proxy.nix
    ./nginx-file-server.nix
    ./reverse-proxy-maker.nix
    ./users.nix
    # OwnTracks: the phone's public endpoint and Dave's setup page.
    ../../modules/nixos/owntracks/edi.nix
  ];

  networking.useDHCP = true;

  # Started by BIOS, no EFI variables. RAM here: 4G-0x179ffffff (and below 2G).
  hyper.selfHeal.bootReport.ramLogAddress = "0x170000000";

  # KVM guest (virtio only): loads no firmware file, and its host owns the
  # microcode. ../../modules/nixos/firmware-only.nix
  hyper.firmwareOnly = [ ];

  services.porkbun.ipv4Entries = [
    "bruch-bu.de/A/casa"
    "bruch-bu.de/A/playa"
  ];
  services.porkbun.ipv6Entries = [
    "bruch-bu.de/AAAA/casa"
    "bruch-bu.de/AAAA/playa"
  ];

  # Fleet alerts to Telegram (../../modules/nixos/monitoring-alerts.nix);
  # needs the grafana-telegram vars.
  hyper.monitoringAlerts.telegram.enable = true;
}
