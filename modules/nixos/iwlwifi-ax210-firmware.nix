# Intel AX210 firmware: the corrected upstream build for amy's card.
#
# amy's AX210 (iwlwifi, PCI c0:00.0) loads iwlwifi-ty-a0-gf-a0-89.ucode.
# linux-firmware 20261124 ships build core24.90-60 (revision a67023b2),
# which Intel withdrew on 2026-12-14 ("This fw is not the correct one",
# linux-firmware 217d1000) and replaced with core24.90-57 (revision
# 460b5ccf, linux-firmware 7fce6f02), ucode and PNVM together. That is the
# build that died on amy at a resume on 2026-12-16 (iwlwifi "Failed to
# start RT ucode: -110", root port link down; only a cold boot revived it).
#
# Honest scope: the closest reports (Framework forum 83113, kernel
# bugzilla 222288) show AX210 deaths across s2idle on AMD with other
# builds too, and no module option, ASPM or D3cold tweak is known to fix
# them. On amy the death followed a back-to-back suspend triggered by the
# power key (./power-key-lock.nix removes that trigger). This module only
# moves off a build its vendor withdrew. It retires itself once nixpkgs'
# linux-firmware is from 2026-12-14 or later.
{ lib, pkgs, ... }:
let
  rev = "7fce6f02416348da6dd874c627550bfea12fb8ad";
  fetch =
    name: hash:
    pkgs.fetchurl {
      url = "https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git/plain/intel/iwlwifi/${name}?id=${rev}";
      name = "${name}-${builtins.substring 0 8 rev}";
      inherit hash;
    };
  ucode = fetch "iwlwifi-ty-a0-gf-a0-89.ucode" "sha256-jqU+GRaGpOsr2JkPFyaKM6TuqBoL63awouJSjucJ+lQ=";
  pnvm = fetch "iwlwifi-ty-a0-gf-a0.pnvm" "sha256-HS1cccxitBFMe2AQftf2KIG/+iBxLhXii6tntiAmoWI=";
  ax210Firmware = pkgs.runCommand "iwlwifi-ty-a0-gf-a0-${builtins.substring 0 8 rev}" { } ''
    for d in $out/lib/firmware $out/lib/firmware/intel/iwlwifi; do
      install -Dm444 ${ucode} $d/iwlwifi-ty-a0-gf-a0-89.ucode
      install -Dm444 ${pnvm} $d/iwlwifi-ty-a0-gf-a0.pnvm
    done
  '';
in
{
  # buildEnv: lower meta.priority wins (linux-firmware has 6, this the
  # default 5); list order only breaks ties. Both paths verified in the
  # built firmware env.
  hardware.firmware = lib.mkIf (lib.versionOlder pkgs.linux-firmware.version "20261214") (
    lib.mkBefore [ ax210Firmware ]
  );
}
