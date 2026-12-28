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
#   any-login-shell.patch
#     Agave asks a computer (facts, usage, tasks, Wi-Fi, a liquify run's
#     restart) by handing POSIX scripts to root's login shell. Root's is
#     fish on our desktops (../../../shell-profile.nix), which refuses them
#     (status 127, every 15 s): each script now runs in `/bin/sh -c '...'`,
#     quoted so that sh, bash and fish read the same. Its test runs every
#     one of these commands through a real fish. Not covered, as they come
#     with a connector and not with the server: the ssh commands of
#     git-repo's bring.sh and of the icloud-photos skill (upstream's
#     catalogue/), which still need a POSIX login shell; nor agave-recipes'
#     status script for Macs, whose root has one by default.
#   *-test.patch: their tests (internal/web, internal/priv), run with the
#     rest of upstream's Go suite by the check `agave-patches` (the server
#     build itself has no tests).
{ inputs, system }:
let
  upstream = inputs.agave;
  pkgs = upstream.inputs.nixpkgs.legacyPackages.${system};
  patches = [
    ./sync-while-a-card-waits.patch
    ./any-login-shell.patch
  ];
  tests = [
    ./sync-while-a-card-waits-test.patch
    ./any-login-shell-test.patch
  ];
in
{
  # services.agave.package (and privPackage, its default) of agave-fleet
  package = upstream.packages.${system}.agave.overrideAttrs (old: {
    patches = (old.patches or [ ]) ++ patches;
  });
  # upstream's own check of its Go suite, on the patched source
  check = upstream.checks.${system}.agave.overrideAttrs (old: {
    pname = "agave-patches-check";
    patches = (old.patches or [ ]) ++ patches ++ tests;
    nativeCheckInputs = old.nativeCheckInputs ++ [ pkgs.fish ];
  });
}
