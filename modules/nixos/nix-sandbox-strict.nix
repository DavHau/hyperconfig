# som's nix-daemon builds for users it does not trust: every container on
# som (all are services.container-slots: the hyperhermes agents' slots and
# the others like asof; each talks to this host daemon socket,
# hyperhermes/modules/container-slots.nix), every hyperhermes agent and
# `nixremote`, the remote-building builder account
# (../clan/remote-building). ./nix-gc.nix sets sandbox = "relaxed", which
# lets any of them run a `__noChroot` derivation unsandboxed on the host as
# a build user: full filesystem view and host network. Strict sandboxing
# refuses those derivations outright. impure-derivations and recursive-nix
# (./nix-gc.nix) stay enabled; their builds still run sandboxed.
#
# The network of fixed-output and impure derivations, which the sandbox
# does not isolate, is left the internet only by
# ./zt-eu-lan-guard/nix-build-egress.nix (every range the agents' guard
# refuses, loopback, som's own addresses); here it also refuses som's home
# LAN and its slots' /64 and the isolated slots' blocked destinations,
# mirroring the isolated slots' forward policy
# (hyperhermes/modules/container-slots.nix, isolated-out).
{ config, lib, ... }:
let
  slots = config.services.container-slots;
in
{
  # The guard brings the egress module and its ranges.
  imports = [ ./zt-eu-lan-guard ];

  nix.settings.sandbox = lib.mkForce true;
  # Builds' scratch trees (sandbox /build) on the store's zfs dataset, not
  # /tmp. Nix's default today; pinned so a default change can't move the
  # multi-GB CUDA/VM build trees elsewhere. (The 11-16 "No space left on
  # device" in nvcc was the whole pool full, store growth, not this dir.)
  # ./nix-build-scratch puts them on a dataset of their own.
  nix.settings.build-dir = lib.mkDefault "/nix/var/nix/builds";

  hyper.nixBuildEgress = {
    enable = true;
    extraBlockedDestinations = [
      slots.lanIPv4
      "${slots.ipv6Prefix}::/64"
    ]
    ++ slots.isolatedBlockedDestinations;
  };
}
