# The fallback SSH route's dumbpipe (clan-core's p2p-ssh-iroh service: it
# forwards iroh connections to the local sshd), newer than nixpkgs' 0.39.0.
# Imported on every machine through the p2p-ssh-iroh instance
# (modules/flake-parts/nixosConfigurations.nix), the installer included,
# which ../security-fixes.nix leaves out; test: ./test.nix.
#
# Why: 0.39.0 leaves its accept loop, and so exits with status 0, at the
# first incoming packet that can't be accepted. No client is needed for
# that: iroh probes several relays every 20-26 s and drops the slower
# probes once three have answered; a late packet of a dropped probe then
# looks like a new connection whose first packet fails to authenticate.
# The listener ended about every 36 s and cut every session through it.
# Fixed in 0.40.0 (upstream PR 112: log it, keep listening).
# 0.40.3 also has the fix for GHSA-58v7-prvq-5462 (noq-proto < 1.6.0: any
# remote can crash a listener with forged Initial packets).
#
# Who may connect is unchanged: the same key and tickets, and sshd still
# decides on every login. A no-op once nixpkgs has 0.40.4: drop it then
# (and its entry in ../infra-space/inputs-bump/pins.json).
{
  nixpkgs.overlays = [
    (_final: prev: {
      dumbpipe =
        if prev.lib.versionAtLeast prev.dumbpipe.version "0.40.4" then
          prev.dumbpipe
        else
          prev.dumbpipe.overrideAttrs (
            finalAttrs: _: {
              version = "0.40.4";
              src = prev.fetchFromGitHub {
                owner = "n0-computer";
                repo = "dumbpipe";
                tag = "v${finalAttrs.version}";
                hash = "sha256-M/+LF1ha3r63Ac+tOElNRsU38bX0B1fvAoOT15HSgRg=";
              };
              cargoHash = "sha256-Lr3rCmYH03o5r00XYOMa/TbEMWFOIl4yrspLq85SSoM=";
            }
          );
    })
  ];
}
