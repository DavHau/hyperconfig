# Host keys of the site routers' post-quantum ssh listener (sites.nix
# `pqSsh`, ../pkgs/dropbear-pq), generated on the router at its first
# start and pinned here from site-routers-apply's output. apply.py fails
# when the live key differs; ../machines/som/roman-site-routers.nix puts
# them into som's known_hosts. Kept across a keep-settings firmware
# upgrade (/lib/upgrade/keep.d/dropbear-pq); re-pin only after a factory
# reset.
{
  # casa, first start 2026-12-04.
  router-waldkirch = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIG89dCTO0EHdpeTiuYcpFw/TNqAHcmtQjwgfcI50GtM/";
  # playa, first start 2026-12-04.
  router-tossa = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB1i5tQHjjoVNRVl5Z/1WfSaMfiFEAFggi6s14pcTlDs";
}
