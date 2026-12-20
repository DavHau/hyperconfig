# Our patches on upstream Agave (the flake input `agave`, docs/agave.md
# "Upstream, as pinned"), each with the upstream test that holds it, until
# upstream takes them:
#   sync-while-a-card-waits.patch
#     1. The repository sync (internal/web/remote.go) skipped every run
#        while the agent was "in a turn", and a turn that asked a member
#        through confirm_action stays open until the card is answered: one
#        unanswered card stopped Agave following GitHub's main for days
#        (2026-12-18 03:40 until fixed). A turn that only waits on a card
#        now holds no sync back (Hub.AwaitsMember); a turn at work still
#        does, and remote-sync never merges into the agent's uncommitted
#        files anyway (it answers Busy).
#     2. The notice of merged commits told the agent to offer an update of
#        the computers for every commit anyone pushed; with a second
#        deployer (Hermes' nightly deploy) that offered deploys of what the
#        fleet already ran. It now defers to the repository's own rules
#        (AGENTS.md, skills/fleet-deploy: "After a merge").
#   sync-while-a-card-waits-test.patch: its tests (internal/web), run by
#     the check `agave-patches` (the server build itself has no tests).
{ inputs, system }:
let
  upstream = inputs.agave;
  pkgs = upstream.inputs.nixpkgs.legacyPackages.${system};
  patches = [ ./sync-while-a-card-waits.patch ];
in
{
  # services.agave.package (and privPackage, its default) of agave-fleet
  package = upstream.packages.${system}.agave.overrideAttrs (old: {
    patches = (old.patches or [ ]) ++ patches;
  });
  # the upstream suite's remote tests on the patched source
  check =
    (pkgs.callPackage "${upstream}/package.nix" {
      doCheck = true;
      assets = upstream.inputs.agave-assets;
    }).overrideAttrs
      (old: {
        pname = "agave-patches-check";
        patches = (old.patches or [ ]) ++ patches ++ [ ./sync-while-a-card-waits-test.patch ];
        checkFlags = [ "-run=^TestRemote" ];
      });
}
