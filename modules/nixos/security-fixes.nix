# Fleet-wide package security overrides (a CVE fix before nixpkgs has
# it): the overlay list ./security-fixes/overlays.nix and patch files next
# to it (./security-fixes/<name>.patch), and newer kernels
# (./security-fixes/kernel.nix) and kernel patches
# (./security-fixes/kernel-6.18-tcp), applied on every machine but the
# installer; the overlay list also in every space's guest
# (./spaces/host.nix). Used by the security nights (infra-space/security-jobs.nix)
# and by hand.
{ inputs, ... }:
{
  # kernel holes no 6.18 release fixes yet
  imports = [ ./security-fixes/kernel-6.18-tcp ];

  # CVE-2026-157777 (fixed in 7.3.11, no 6.18 release has it): whoever may open
  # /dev/kfd, AMD's GPU compute device, can make the kernel oops with its lock
  # held. systemd's default is 0666, so every tenant could. Nothing here uses it
  # (ollama and llama-swap run on Vulkan, through /dev/dri). A running machine
  # needs `udevadm trigger --subsystem-match=kfd` or a reboot. Drop with a 6.18
  # that has the fix.
  services.udev.extraRules = ''
    SUBSYSTEM=="kfd", GROUP="render", MODE="0660"
  '';

  nixpkgs.overlays = import ./security-fixes/overlays.nix ++ [
    (import ./security-fixes/kernel.nix inputs.nixpkgs-kernel)
  ];
}
