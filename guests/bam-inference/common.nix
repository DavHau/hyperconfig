# Copied from hyperconfig modules/nixos/common.nix for the standalone guest
# flake (a flake cannot import files outside its root). One adaptation:
# - users.mutableUsers = false dropped: the VM's root console password was
#   set imperatively; freezing the user DB would silently remove it.
# One addition: the ssh keepalive default every hyperconfig machine gets.
{
  config,
  lib,
  ...
}: {
  hardware.enableAllHardware = lib.mkDefault true;
  boot.initrd.availableKernelModules = ["vmd"];

  # perlless-profile guard from upstream common.nix (see hyperconfig for
  # the amy-lockout story); harmless to pin off here too.
  services.userborn.enable = false;
  system.etc.overlay.enable = false;

  programs.fish.enable = true;

  services.openssh.enable = true;

  services.zerotierone.enable = lib.mkDefault true;
  services.zerotierone.joinNetworks = [
    "af415e486f4514ce" # home
  ];

  # hyperconfig's ssh keepalive default (hyperhermes/modules/ssh-keepalive.nix
  # there; this flake cannot import it): a last `Host *`, first match wins.
  programs.ssh.extraConfig = lib.mkAfter ''
    Host *
      ServerAliveInterval 15
      ServerAliveCountMax 4
  '';

  zramSwap.enable = true;
  zramSwap.memoryPercent = 100;

  # nix features
  nix.settings.system-features = [
    "uid-range"
  ];
  nix.settings.auto-allocate-uids = true;
  nix.settings.experimental-features = [
    "auto-allocate-uids"
    "cgroups"
    # No ca-derivations (docs/security/nix-ca-realisation.md in hyperconfig).
  ];
}
