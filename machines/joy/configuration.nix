{pkgs, inputs, ...}: {
  imports = [
    inputs.nixos-hardware.nixosModules.framework-12-13th-gen-intel
    # Mainline drives the Framework EC since 6.14; the out-of-tree kmod also
    # breaks aggregateModules (no .ko.cer, nixpkgs#575192).
    { hardware.framework.enableKmod = false; }
    ../../modules/nixos/common.nix
    ../../modules/nixos/common-tools.nix
    ../../modules/nixos/sbox.nix
    ../../modules/nixos/omp-joy.nix
    ../../modules/nixos/home-printer.nix
    # idle lock after 10 min
    ../../modules/nixos/dave-desktop/idle.nix
    # red "Restart Needed" in the panel when a new kernel waits for a reboot
    ../../modules/nixos/restart-needed
    # `bandwidth-saver on|off` (bar button on amy) for slow links.
    ../../modules/nixos/bandwidth-saver
    ./output-formats.nix
  ];

  nixpkgs.hostPlatform = "x86_64-linux";
  boot.loader.systemd-boot.enable = true;
  hardware.enableAllHardware = true;

  services.desktopManager.plasma6.enable = true;
  services.displayManager.sddm.enable = true;
  services.displayManager.sddm.wayland.enable = true;
  services.printing.enable = true;

  networking.networkmanager.enable = true;
  services.resolved.enable = true;

  # AirDrop-alike file transfer; opens tcp+udp 53317 for discovery/receiving
  programs.localsend.enable = true;

  environment.systemPackages = with pkgs; [
    firefox
    gimp
    inkscape
    krita
    libreoffice
    telegram-desktop
    maliit-keyboard
    xournalpp
    rnote
  ];

  # Roams and goes offline on purpose (docs/self-heal.md, per-machine policy).
  hyper.selfHeal.roaming = true;
  # Roaming laptop: carries no other machine's yggdrasil traffic
  # (../../modules/nixos/yggdrasil).
  hyper.yggdrasil.noTransit = true;
  hyper.bandwidthSaver.enable = true;
}
