# Principals of the vault NFS export, pinned to the same numeric ids on the
# server (bam) and every wg-vault client. The export is sec=sys, so a numeric
# uid/gid on a client IS the identity nfsd checks against bam's file modes;
# anything not pinned identically on both sides is meaningless as an ACL.
#
# Three tiers:
#   `vault`    (gid 1101) read+write on the datasets. Members: dave (uid 1000
#              on bam/som/vit, 1001 on amy), grmpf (amy, uid 1000 - on the
#              wire the same principal as dave elsewhere).
#   `vault-parquet-rw` (gid 1107) read+write on /vault/parquet only.
#              Members: slot-asof, slot-mm (som; the asof and mm container
#              slots' shares, machines/som/container-slots.nix).
#   `vault-ro` (gid 1103) read-only on /vault/parquet. Members: stefan,
#              momentum, hsjobeki, dave-hermes, egg, pinpox, adam, j, willi, domi, rti, chris, b3x, joe, daniel, voice, fpv, janine, wiwo - each user's own
#              module adds the group (users/*-vault.nix, *-hermes.nix);
#              slot-stefan-pq (som; primary group, the stefan-pq container
#              slot's read-only share, machines/som/stefan-pq.nix).
# The client sends its own gid list, so membership is granted per host: a
# reader reads from every wg-vault client whose config imports its module.
# root on any client is root on the pool (no_root_squash,
# vault-nfs-server.nix).
#
# Authorization on the pool is Unix modes plus POSIX ACLs, set by hand on
# bam (not tmpfiles: the datasets are nofail mounts and a rule that ran
# against an unmounted /vault would chmod the XFS root's placeholder dirs;
# and the layout below /vault/parquet is data, not this repo's business).
# The datasets are acltype=posix. Rule: /vault (a plain dir on bam's XFS
# root) is root:root 0755, traversal only - nothing is written there; every
# dataset mountpoint and every tree below grants g:vault rwx plus a default
# ACL (media/misc/photos: root:vault 2770; parquet keeps "other" r-x), so
# files written by any writer come out group-writable and reader-readable
# regardless of umask. Keep secrets off /vault entirely: the recursive
# setfacl below re-grants readers on every file, whatever its mode.
#
#   setfacl -R -m g:vault:rwX -m d:g:vault:rwx <tree>          # any dataset
#   setfacl -R -m g:vault-ro:rX -m d:g:vault-ro:rx <tree>      # /vault/parquet
#   setfacl -R -m g:vault-parquet-rw:rwX -m d:g:vault-parquet-rw:rwx <tree>
#
# When adding readers to an existing tree, set the ACL before closing the
# modes, or the readers lose access in between.
#
# Exception: /vault/misc/scans (bam's scan page, modules/nixos/scan-trigger)
# is Dave's alone: dave 0700/0600 and no ACLs. Leave it out of a recursive
# setfacl over /vault/misc; if one runs anyway, scan-deliver strips the ACLs
# again on its hourly sweep.
#
# /vault/parquet's "other" r-x lets any uid read most of it. Agents kept
# off the vault (`vault = false`, machines/som/hermes-agents-data.nix:
# the guest and untrusted profiles and a few exceptions) therefore get a named-user deny on the pool root, which blocks every
# dataset below it. They are listed in `hyper.vaultIds.deniedUsers` below
# (som asserts that every such agent is, with its uid); on bam, for each:
#
#   setfacl -m u:<uid>:--- /vault
#
# Applied by hand, like the ACLs above (/vault's datasets are nofail
# mounts); `getfacl /vault` on bam shows what is applied. The clients mount
# the datasets one by one, past that directory, so ./vault-nfs-client.nix
# puts the same denies on their own /vault, by itself.
#
# Pinned ids: 1002 stefan, 1004 egg, 1005 dave-hermes, 1100 momentum,
# 1101 vault (gid), 1102 hsjobeki, 1103 vault-ro (gid), 1104 pinpox,
# 1105 adam, 1106 j, 1107 vault-parquet-rw (gid), 1108 willi, 1109 domi, 1110 rti, 1111 chris, 1112 b3x, 1113 joe (no vault access, denied above),
# 1114 thaigersprint (no vault access, denied above), 1115 (was bumper,
# retired, do not reuse), 1116 roman (som's
# Home Assistant agent, no vault access, denied above), 1117 daniel,
# 1118 daniel-meli (no vault access, denied above), 1119 voice (the Voice
# PE's untrusted agent, modules/nixos/voice-gateway), 1120 fpv (Project
# FPV, dave's and adam's shared agent), 1121 janine, 1122 wolfgang
# and 1123 anke (no vault access, denied above), 1124 davhau-bot (Dave's
# Zulip bot, machines/som/davhau-bot.nix; no vault access, denied above),
# 1125 wiwo, 1126 amunsen (no vault access, denied above),
# 1200 agent,
# 1201 slot-asof, 1202 slot-mm, 1203 infra (uid and gid; the infra-space
# container's user, no host account: infra-space/default.nix; on members
# the gid is also the memberless host group infra-space-gcroot,
# infra-space/gcroots.nix; not a vault
# principal, only kept clear of host users because it owns the container's
# home on the host), 1204 infra-space-ssh (uid and gid; the members' system
# user forwarding to the container's sshd, pinned for the host's nftables
# owner gate: infra-space/default.nix; not a vault principal), 1205
# geninf-space (was gi-infra) and 1206 geninf-space-ssh, 1207/1208 (were
# agave and agave-ssh, retired, do not reuse) (the same pair for the
# named spaces on som: each space's container user, owning its home
# under /var/lib/spaces, and its sshd forwarder there;
# spaces/registry.nix; not vault principals), 1209 voice-gateway (uid and
# gid; som's Voice PE router, modules/nixos/voice-gateway; not a vault
# principal), 1214 the voice desktop app container's user `hermes` and
# 1215 the infra-space one's (uid and gid; each owns its home on Dave's
# desktops, dave-desktop/apps.nix; not vault principals), 1216 infra (uid
# and gid; som's system user standing for the infra-space agent's mailbox),
# 1217 infra-browser (its Camofox server; both infra-space/agent-tools.nix),
# 1218 searxng-candidate (uid and gid; som's sandboxed scratch SearXNG of
# the nightly bump, searxng-canary/candidate.nix, Mullvad-tunneled); none
# are vault principals. 1219 slot-stefan-pq (som; vault-ro only, see the
# tiers above). 1220/1221 retired (were agave-host and agave-host-ssh,
# Dave's first self-hosted Agave; do not reuse). 1222 residential-proxy (uid and
# gid; som's Mullvad-tunneled gateway to Evomi, residential-proxy/; not a
# vault principal). 1223 retired
# (was infra-jobs, the infra-space guest's security-job account, removed
# 2026-12). 1224 voice-sophon (uid and gid; som's Sophon bridge,
# voice-sophon/; not a vault principal). 1225 bitmagnet (uid and gid;
# som's Mullvad-tunneled DHT crawler, bitmagnet/; not a vault principal).
# 1226 tribler (uid and gid; som's Mullvad-tunneled Tribler, tribler/;
# not a vault principal). 1227 webtor (uid and gid; som's
# Mullvad-tunneled rootless Webtor container, webtor/; its subuid/subgid
# range is 0x70000000 + 65536; not a vault principal). 1228 headwind-mdm
# (uid and gid; som's Headwind MDM server and its PostgreSQL,
# headwind-mdm/; not a vault principal). 1229 comet (retired 2026-12-21 with
# som's Comet add-on; uid, gid and subuid range 0x70010000 + 65536 stay
# unused). 1230 subtitle-ai (uid and
# gid; som's Thai subtitle add-on, subtitle-ai/; not a vault principal).
# 1231 protonvpn (uid and gid; som's ProtonVPN tunnel resolver and NAT-PMP
# port forwarder, mullvad-egress/; not a vault principal). 1232 dubd (uid
# and gid; som's AI-dubbing orchestrator, dubbing/; not a vault principal).
# 1233 dub-worker (uid and gid; vit's AI-dubbing GPU worker,
# dubbing/worker.nix; not a vault principal). 1234 nuvio-addon (uid and
# gid; som's per-person Nuvio add-on, nuvio-addon/; not a vault principal).
# 1235 agave-fleet and 1236 agave-fleet-ssh (the agave-fleet space's user
# and sshd forwarder, as 1205/1206 above; not vault principals; inside its
# guest Agave's t-infra/t-infra-tun are 59000/59001, guest ids only,
# ./spaces/agave/guest.nix). 1237 hycanvas (uid and gid; som's public
# design editor and its PostgreSQL, hycanvas/; not a vault principal).
# 1238 hycanvas-ai (uid and gid; its AI shim; not a vault principal).
# 1239 pebble-link (uid and gid; som's end of the Pebble watch link,
# pebble-link/; not a vault principal). 1240 agave-roman and 1241
# agave-roman-ssh (the agave-roman space's, as 1235/1236; not vault
# principals). 1242 webtor-vault-gc (uid and gid; som's cleaner of Webtor's
# vault, webtor/vault-gc.nix; API only, not a vault principal). 1243
# pebble-link-roman (uid and gid; the link of Roman's watch, as 1239).
# 1244 phone-adb-dave (uid and gid; som's end of a phone's adb tunnel,
# phone-adb/; not a vault principal). 1245 phone-adb-roman (uid and gid;
# the same for Roman's phone).
# gid 1100 stays unallocated.
# These container uids are their on-disk owners only: inside, each space
# container runs in its own user namespace (spaces/host.nix,
# privateUsers), container uid n being host uid 0x50000000 +
# 0x10000 * <veth slot> + n (slot 64 * <third octet of the guest's
# 10.235.x.y> + y / 4: infra-space 0, geninf-space 1, agave-fleet 4,
# agave-roman 5, the desktop app
# containers 64 + index); the hermes container slots have 0x60000000 up
# (hyperhermes/modules/container-slots.nix). No host account in either.
{ lib, ... }:
{
  options.hyper.vaultIds.deniedUsers = lib.mkOption {
    type = lib.types.attrsOf lib.types.int;
    readOnly = true;
    description = ''
      uids with a named-user deny ACL on /vault (name -> uid): on bam set
      by hand (see the header), on the clients by ./vault-nfs-client.nix.
    '';
  };

  config.hyper.vaultIds.deniedUsers = {
    joe = 1113;
    thaigersprint = 1114;
    roman = 1116;
    daniel-meli = 1118;
    wolfgang = 1122;
    anke = 1123;
    davhau-bot = 1124;
    amunsen = 1126;
  };

  config.users.groups.vault.gid = 1101;
  config.users.groups.vault-ro.gid = 1103;
  config.users.groups.vault-parquet-rw.gid = 1107;

  config.users.users.momentum = {
    isNormalUser = true;
    uid = 1100;
    description = "momentum - read-only vault consumer";
    extraGroups = [ "vault-ro" ];
  };
}
