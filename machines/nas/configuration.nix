# Edit this configuration file to define what should be installed on
# your system.  Help is available in the configuration.nix(5) man page
# and in the NixOS manual (accessible by running ‘nixos-help’).

{ config, lib, pkgs, inputs, self, ... }:

{
  imports =
    [ # Include the results of the hardware scan.
      inputs.srvos.nixosModules.mixins-systemd-boot
      ../../modules/nixos/common.nix
      ../../modules/nixos/common-tools.nix
      ../../modules/nixos/sbox.nix
      ../../modules/nixos/role-parasit.nix
      ../../modules/nixos/role-sshuttle-server
      ../../modules/nixos/role-iodine/default.nix
      ./porkbun.nix
      ./automount
      ./hardware-configuration.nix
      ./smokeping.nix
      ./users.nix
      ./roman-agent-ssh.nix
      ./container-slots.nix
      ../../modules/nixos/slot-backup/server.nix
      ./slot-web.nix
      ./file-browser-roman.nix
      ./firewall.nix
      ./self-heal.nix
    ];


  clan.core.networking.targetHost = "root@nas";

  documentation.nixos.enable = false;
  documentation.man.enable = false;

  nixpkgs.hostPlatform = "x86_64-linux";

  nixpkgs.config.allowUnfreePredicate = pkg: builtins.elem (lib.getName pkg) [
    "zerotierone"
  ];

  # Use the systemd-boot EFI boot loader.
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;
  boot.zfs.requestEncryptionCredentials = false;

  # kernel
  # WOL doesn't work if r8169 used
  # boot.blacklistedKernelModules = [ "r8169" ];
  boot.extraModulePackages = [
    # needed for gigabit ethernet adapter, since r8169 is disabled above
    # TODO: currently broken, but could be updated in nixpkgs
    # config.boot.kernelPackages.r8168
  ];

  # power
  powerManagement.cpuFreqGovernor = "ondemand";

  virtualisation.docker.enable = true;

  networking.hostName = "nas"; # Define your hostname.
  networking.hostId = "d523969b"; # Define your hostname.
  networking.useDHCP = true;

  # Firmware this box loads (../../modules/nixos/firmware-only.nix): its
  # only NIC, an RTL8168g (r8169, XID 4c0). The Haswell iGPU (i915) and the
  # SAS HBAs (mpt3sas) load no file.
  hyper.firmwareOnly = [ "rtl_nic/rtl8168g-*" ];
  hardware.cpu.intel.updateMicrocode = true;
  # networking.interfaces.enp3s0.useDHCP = true;
  # networking.interfaces.enp3s0.ipv4.addresses = [
  #   { address = "192.168.178.2"; prefixLength = 24; }
  # ];
  networking.interfaces.enp0s20u7.ipv4.addresses = [
    { address = "10.99.99.1"; prefixLength = 24; }
  ];
  services.zerotierone.enable = true;
  services.zerotierone.joinNetworks = [
    "af415e486f4514ce"  # home
    "12ac4a1e71b04480"  # manu
    "363c67c55a553deb"  # papa
  ];

  # Enable the OpenSSH daemon.
  services.openssh.enable = true;
  services.openssh.settings.PasswordAuthentication = lib.mkForce null;
  programs.mosh.enable = true;

  # banning
  # fail2nix enables sshd module by default
  # services.fail2ban.enable = true;

  # mDNS
  services.avahi.enable = true;

  environment.systemPackages = with pkgs; [
    borgbackup
    htop
    screen
    vim
  ];
  # Open ports in the firewall.
  # networking.firewall.allowedTCPPorts = [ ... ];
  # networking.firewall.allowedUDPPorts = [ ... ];
  # Or disable the firewall altogether.
  # networking.firewall.enable = false;
  networking.firewall.extraCommands =
    ''iptables -t raw -A OUTPUT -p udp -m udp --dport 137 -j CT --helper netbios-ns'';

  # pool11 is imported at boot (zfs-import-pool11.service) and mounted by
  # zfs-mount.service (`zfs mount -a`) from its own mountpoint property
  # (/pool11, not legacy). Never add a `fileSystems."/pool11"` entry again:
  # a second mount of the same dataset made pool11.mount Require the import
  # unit, so a switch that changed the import unit unmounted the whole pool,
  # and on restart pool11.mount raced `zfs mount -a` ("dataset is busy") ->
  # local-fs.target failed -> emergency mode on the live machine (Nov 2026).
  # modules/nixos/zfs-mount-guard rejects such entries fleet-wide.
  # Migrating a generation that still has pool11.mount: never live-switch
  # (switch-to-configuration stops the removed mount unit = unmounts
  # /pool11 and everything below it, checks.zfs-double-mount shows it);
  # use `switch-to-configuration boot` and reboot.
  boot.zfs.extraPools = [ "pool11" ];

  # Test-only: a deliberately failing mount, applied ONLY to the VM build
  # (`system.build.vm` / `nix run .#nas-vm`), never to the real host.
  # The device label never exists in the VM, and without `nofail` a failed
  # mount is fatal -> local-fs.target fails -> systemd drops into
  # emergency.target. The short device-timeout makes it fail fast instead
  # of hanging on the default 90s device wait.
  virtualisation.vmVariant.virtualisation.fileSystems."/mnt/emergency-test" = {
    device = "/dev/disk/by-label/this-device-does-not-exist";
    fsType = "ext4";
    options = [ "x-systemd.device-timeout=5s" ];
  };

  system.stateVersion = "21.11"; # Did you read the comment?
}

