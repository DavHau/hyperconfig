{config, ...}: {
  imports = [
    ./common.nix
    ./common-tools.nix
    ./vllm.nix
    ./llama-minimax.nix
    ./ik-llama-minimax.nix
    ./vllm-minimax-gguf.nix
    ./llama-qwen36.nix
    ./vllm-qwen36-27b.nix
    ./network.nix
  ];

  networking.hostName = "inference";
  boot.loader.systemd-boot.enable = true;
  # false: installed from the host via nixos-install; systemd-boot's
  # fallback copy (EFI/BOOT/BOOTX64.EFI) is what OVMF boots.
  boot.loader.efi.canTouchEfiVariables = false;
  boot.kernelParams = ["console=ttyS0,115200"];
  services.openssh.enable = true;


  # NVIDIA: Blackwell requires the open kernel modules, >=570.
  # nvidiaPackages.latest = 610.43.03 at lock time (2026-07-25).
  services.xserver.enable = false;
  hardware.graphics.enable = true;
  hardware.nvidia = {
    open = true;
    modesetting.enable = false;
    nvidiaPersistenced = true;
    package = config.boot.kernelPackages.nvidiaPackages.latest;
  };
  services.xserver.videoDrivers = ["nvidia"]; # loads driver; no X server runs
  nixpkgs.config.allowUnfree = true;
  # Dave's keys from the fleet registry (../../modules/admin-ssh-keys.nix;
  # this flake reads it from the hyperconfig tree it lives in). The ed25519
  # one has always carried the comment "grmpf" here.
  users.users.root.openssh.authorizedKeys.keys = let
    admin = import ../../modules/admin-ssh-keys.nix;
  in [
    "${admin.dave} grmpf"
    admin.dave-tpm
  ];
  nix.settings.experimental-features = ["nix-command" "flakes"];
  system.stateVersion = "26.11";
}
