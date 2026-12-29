# Proxmox KVM guest in Singapore (provider search domain sgp3): 1 vCPU, 1G RAM,
# 30G virtio-scsi disk, SeaBIOS. Hardware detail lives in ./facter.json.
{ ... }:
{
  imports = [
    ./agave-proof.nix
    ../../modules/nixos/common.nix
    ../../modules/nixos/common-tools.nix
    ../../modules/nixos/ipv4-forward.nix
    # The fleet's login at this VPS's provider (reverse DNS); nothing on sgp.
    ../../modules/nixos/ultahost-account.nix
  ];

  # Public IPv4 lent to som (../../modules/nixos/ipv4-forward.nix): all
  # inbound IPv4 goes through the tunnel to som, 22/tcp included; sgp's own
  # SSH on the public address is port 21.
  hyper.ipv4Forward.role = "gateway";
  # som's mail server delivers on 25/tcp as this address (agents' sending).
  hyper.ipv4Forward.outboundTcpPorts = [ 25 ];

  clan.core.networking.targetHost = "root@38.89.142.76:21";

  # No EFI variables. RAM here: 1M-0x3ffd9fff; GRUB fills it from the top.
  hyper.selfHeal.bootReport.ramLogAddress = "0x30000000";

  # Proxmox guest (virtio only): loads no firmware file, and its host owns
  # the microcode. ../../modules/nixos/firmware-only.nix
  hyper.firmwareOnly = [ ];

  # 1G of RAM: zram (common.nix) plus a disk swapfile so a nix evaluation or
  # a service spike does not hit the OOM killer.
  swapDevices = [
    {
      device = "/var/lib/swapfile";
      size = 2048;
    }
  ];

  # Static addressing from the provider (no DHCPv4, no DHCPv6 server on the
  # segment). The VM has exactly one NIC; match it by type, not MAC (a panel
  # reinstall may hand out a new MAC) nor name (facter recorded Ubuntu's eth0,
  # NixOS calls it ens18). The unit sorts before facter's 40-eth0 and the
  # 99-ethernet-default-dhcp fallback.
  #
  # IPv6: the provider assigns 2402:4480:2:2::140:3c/127 and one of the two
  # routers advertises exactly that prefix; the default route comes from the
  # RA (two link-local routers).
  systemd.network.networks."10-uplink" = {
    matchConfig = {
      Type = "ether";
      Kind = "!*";
    };
    address = [
      "38.89.142.76/24"
      "2402:4480:2:2::140:3c/127"
    ];
    gateway = [ "38.89.142.1" ];
    dns = [
      "1.1.1.1"
      "1.0.0.1"
      "2606:4700:4700::1111"
    ];
    networkConfig.IPv6AcceptRA = true;
    linkConfig.RequiredForOnline = "routable";
  };
}
