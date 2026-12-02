# Internet-only egress for the nix-daemon's build users.
#
# The sandbox gives a build a private network namespace, except fixed-output
# and impure derivations (and, under sandbox = "relaxed", `__noChroot` ones):
# nix gives the private namespace only to the others (CLONE_NEWNET in
# linux-derivation-builder.cc, gated on isSandboxed()), so a fetcher's
# sockets live in the host's namespace and reach whatever the host reaches:
# its own services on loopback and its addresses, the LAN, the overlays
# (yggdrasil, zerotier, wg-vault). Any user may ask the daemon for such a
# build (allowed-users = *), and the build runs as a build uid, not the
# user's, so ./default.nix's uid rules never see it: without this, a guarded
# user reaches the LAN through `nix build` of a fetcher. The output chain
# below leaves the builders the internet only: it refuses every range the
# guard refuses (`hyper.ztEuLanGuard.refusedRanges`, derived, so the two
# can't drift; ./default.nix asserts it), loopback and the host's own
# addresses, and `extraBlockedDestinations`. Substitution is done by the
# daemon itself as root and is not affected (nor are local binary caches
# such as ncro on loopback or harmonia over yggdrasil).
#
# Matching the builders: the fleet runs auto-allocate-uids (../common.nix),
# so a build owns a block of 65536 ids from start-id (default 0x34000000,
# 128 blocks, nix's AutoAllocateUidSettings) and, being in a user
# namespace, uses its first uid as gid too. The socket owner nftables sees
# is that host id, also for builds that are root inside their namespace
# (uid-range). The nixbld group catches the classic nixbldN build users
# (auto-allocate-uids off, or a `__noChroot` build under "relaxed").
#
# Enabled by ./default.nix wherever it guards a user (som, vit); som also
# makes the sandbox strict (../nix-sandbox-strict.nix).
{ config, lib, ... }:
let
  cfg = config.hyper.nixBuildEgress;
  guard = config.hyper.ztEuLanGuard.refusedRanges;
  # Set through nix.settings only (nix's defaults otherwise); a start-id or
  # id-count set in nix.extraOptions would not be seen here.
  startId = config.nix.settings.start-id or 872415232;
  idCount = config.nix.settings.id-count or (65536 * 128);
  isV6 = lib.hasInfix ":";
  set = ds: "{ ${lib.concatStringsSep ", " ds} }";
in
{
  options.hyper.nixBuildEgress = {
    enable = lib.mkEnableOption "internet-only egress for nix build users";
    extraBlockedDestinations = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "2001:db8:1::/64" ];
      description = "Further v4/v6 prefixes build users may not reach, beyond the guard's ranges.";
    };
    blocked4 = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      readOnly = true;
      description = "The IPv4 prefixes refused to build users (rendered into the ruleset).";
    };
    blocked6 = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      readOnly = true;
      description = "The IPv6 prefixes refused to build users (rendered into the ruleset).";
    };
  };

  config = lib.mkMerge [
    {
      hyper.nixBuildEgress.blocked4 = lib.unique (
        [
          "0.0.0.0/8"
          "127.0.0.0/8"
        ]
        ++ guard.ipv4
        ++ lib.filter (d: !isV6 d) cfg.extraBlockedDestinations
      );
      hyper.nixBuildEgress.blocked6 = lib.unique (
        [
          "::/128"
          "::1/128"
        ]
        ++ guard.ipv6
        ++ lib.filter isV6 cfg.extraBlockedDestinations
      );
    }
    (lib.mkIf cfg.enable {
      networking.nftables.enable = true;
      networking.nftables.tables.nix-build-egress = {
        family = "inet";
        content = ''
          chain output {
            type filter hook output priority filter; policy accept;
            meta skuid ${toString startId}-${toString (startId + idCount - 1)} jump builder
            meta skgid ${toString config.users.groups.nixbld.gid} jump builder
          }

          chain builder {
            # Name resolution: a fixed-output build gets the host's
            # /etc/resolv.conf, which points at the systemd-resolved stub.
            ip daddr 127.0.0.53 meta l4proto { tcp, udp } th dport 53 accept
            # The host's own addresses (its public IPv4 and v6 included).
            fib daddr type local reject with icmpx admin-prohibited
            ip daddr ${set cfg.blocked4} reject with icmpx admin-prohibited
            ip6 daddr ${set cfg.blocked6} reject with icmpx admin-prohibited
          }
        '';
      };
    })
  ];
}
