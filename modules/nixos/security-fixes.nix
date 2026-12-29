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

  nixpkgs.overlays = import ./security-fixes/overlays.nix ++ [
    (import ./security-fixes/kernel.nix inputs.nixpkgs-kernel)
  ];
}
