# Sourced by ./build.sh and ./py.sh on vit (/root/vpe-build): the ESPHome
# and Python environments as GC roots in this directory, so nix GC never
# removes them under a running workflow (a py.txt naming a bare store path
# went dead that way on 2026-12-19). Built once, then reused; delete the
# links (or change the pin) to rebuild.
#
# The pin: the nixpkgs revision the current firmware (1.4.1-diggi.7,
# esphome 2026.10.1) was built with. Override with VPE_NIXPKGS=<flake ref>
# for a deliberate ESPHome upgrade (re-flash then follows).
VPE_DIR=${VPE_DIR:-/root/vpe-build}
VPE_NIXPKGS=${VPE_NIXPKGS:-github:NixOS/nixpkgs/d5cc6833999746cffdfe0598f7bc801a57b887a9}

vpe_env() {
  if [[ ! -x $VPE_DIR/esphome-env/bin/esphome ]]; then
    nix build --out-link "$VPE_DIR/esphome-env" "$VPE_NIXPKGS#esphome" >&2
  fi
  if [[ ! -x $VPE_DIR/py-env/bin/python3 ]]; then
    nix build --impure --out-link "$VPE_DIR/py-env" --expr \
      "(builtins.getFlake \"$VPE_NIXPKGS\").legacyPackages.\${builtins.currentSystem}.python3.withPackages (p: [ p.aioesphomeapi ])" >&2
  fi
}
