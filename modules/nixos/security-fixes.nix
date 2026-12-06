# Fleet-wide package security overrides (a CVE fix before nixpkgs has
# it): the overlay list ./security-fixes/overlays.nix and patch files next
# to it (./security-fixes/<name>.patch), applied on every machine. Used by
# the security nights (infra-space/security-jobs.nix) and by hand.
{ ... }:
{
  nixpkgs.overlays = import ./security-fixes/overlays.nix;
}
