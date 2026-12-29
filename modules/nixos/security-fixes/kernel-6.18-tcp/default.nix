# Kernel 6.18: two TCP holes without a fixed 6.18 release (as of 6.18.71).
# Both are open to local users who can make a user namespace (shell accounts
# on most machines), and the settings involved are per network namespace,
# theirs included: no sysctl of the host closes them short of turning user
# namespaces off.
#
# - CVE-2026-157839: IPv4/IPv6 type confusion on receive, kernel memory
#   corruption; also from the same link, after about 2^32 guesses. The
#   sibling of "ConfusedTCP" (CVE-2026-157840, fixed in 6.18.71). The four
#   patches of the 6.18.72 queue, unchanged
#   (git.kernel.org stable-queue.git, queue-6.18, 2026-12-27), so they stop
#   at 6.18.72. Run ./test.nix by hand then (the bump does not build VM
#   tests): `fixed` must still say "dropped".
# - CVE-2026-157707: divide by zero in tcp_rcvbuf_grow(), a crash. Not in
#   that queue; our backport. Stays for all of 6.18: once a release has the
#   fix, the patch no longer applies and the kernel build says so; delete it
#   then.
#
# 7.3 has both since 7.3.11. Cost: the machines' kernel and its modules are
# built here, not fetched from the cache, for every 6.18 release.
{ config, lib, ... }:
let
  inherit (config.boot.kernelPackages.kernel) version;
  before = lib.versionOlder version;
in
{
  boot.kernelPatches = lib.optionals (lib.versionAtLeast version "6.18") (
    lib.optional (before "6.18.72") {
      name = "cve-2026-157839";
      patch = ./cve-2026-157839.patch;
    }
    ++ lib.optional (before "6.19") {
      name = "cve-2026-157707";
      patch = ./cve-2026-157707.patch;
    }
  );
}
