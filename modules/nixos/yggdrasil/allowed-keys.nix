# Peerings only with fleet machines (security-audit 2026-12-13).
#
# yggdrasil listens on tcp://[::]:6443 on every machine, which is open to
# the internet on edi and sgp. clan-core's yggdrasil service means to
# restrict incoming peers to clan members but sets
# `AllowedEncryptionPublicKeys`, the pre-0.5 key that yggdrasil 0.5
# ignores, and with PEM values for half the machines, so ANY node could
# peer with edi/sgp, join our tree (e.g. as its root with a low key) and
# carry or drop fleet traffic. The ygg-input firewall still kept its
# packets away from our services.
#
# Here: `AllowedPublicKeys` = every machine's vars/per-machine/<m>/
# yggdrasil/publicKey (hex, or the PEM SubjectPublicKeyInfo older vars
# hold, decoded here). Undo: hyper.yggdrasil.restrictPeers = false and
# staticInterfaces = null (the certificate check below stays).
# A new machine (or a regenerated key) can peer only once the others are
# redeployed with its key.
#
# Upstream checks that list on incoming peerings of configured listeners
# only: over multicast anybody on the same LAN or ZeroTier network became
# a peer (one of those lets anybody join, ../vpn.nix), and with a low key
# the root of our tree. ./yggdrasil-peer-keys.patch checks it on every
# peering, either direction, and does not call other nodes' beacons.
#
# The handshake alone does not prove the key: a node sends its signed one
# to every caller, nothing in it is fresh, so a stranger can repeat a fleet
# machine's (a multicast password would not help, it is in the same
# signature). Hence, in the same patch, on TLS links (all multicast ones)
# both ends must show the TLS certificate of the key they claim. Plain tcp
# cannot do that: `staticInterfaces` takes it from wireguard only, whose own
# keys say which machine sends. Left open: not which program there, so a
# local user of a wg-edi machine (or a wg-casa device, which nas
# masquerades) could repeat a handshake over it and pose as another
# machine. Closing that needs tls for the static peers, once every machine
# has this patch.
#
# Mixed fleet: a machine without this patch sends its certificate when asked
# and is in the list, so old and new peer both ways. But it still takes a
# stranger as a peer, also under another fleet machine's key, and passes his
# announcements on, so he can be the root
# of EVERY machine's tree until the last one is patched (or shares no
# network with strangers).
#
# Tested by the `yggdrasil-peer-keys` flake check (./test-peer-keys.nix).
{
  config,
  lib,
  ...
}:
let
  cfg = config.hyper.yggdrasil;
  clanDir = config.clan.core.settings.directory or null;
  varsDir = "${clanDir}/vars/per-machine";

  alphabet = lib.stringToCharacters "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  b64val = lib.listToAttrs (lib.imap0 (i: c: lib.nameValuePair c i) alphabet);
  hexByte = n: lib.fixedWidthString 2 "0" (lib.toLower (lib.toHexString n));
  # base64 (with '=' padding) -> list of byte values
  b64decode =
    s:
    let
      chars = lib.stringToCharacters s;
      pad = lib.length (lib.filter (c: c == "=") chars);
      vals = map (c: if c == "=" then 0 else b64val.${c}) chars;
      groups = lib.genList (i: lib.sublist (i * 4) 4 vals) (lib.length vals / 4);
      bytes = lib.concatMap (
        g:
        let
          n = ((lib.elemAt g 0) * 262144) + ((lib.elemAt g 1) * 4096) + ((lib.elemAt g 2) * 64) + (lib.elemAt g 3);
        in
        [
          (n / 65536)
          (lib.mod (n / 256) 256)
          (lib.mod n 256)
        ]
      ) groups;
    in
    lib.take (lib.length bytes - pad) bytes;

  # Ed25519 SubjectPublicKeyInfo DER: 12-byte header + 32-byte key
  pemToHex =
    pem:
    let
      body = lib.concatStrings (
        lib.filter (l: l != "" && !(lib.hasPrefix "-----" l)) (lib.splitString "\n" pem)
      );
      bytes = b64decode body;
    in
    assert lib.length bytes == 44;
    lib.concatMapStrings hexByte (lib.drop 12 bytes);

  toHex =
    raw:
    let
      v = lib.trim raw;
    in
    if lib.hasPrefix "-----BEGIN PUBLIC KEY-----" v then
      pemToHex v
    else
      assert builtins.match "[0-9a-f]{64}" v != null;
      v;

  machines = lib.optionals (clanDir != null && builtins.pathExists varsDir) (
    lib.filter (m: builtins.pathExists "${varsDir}/${m}/yggdrasil/publicKey/value") (
      lib.attrNames (builtins.readDir varsDir)
    )
  );
  fleetKeys = map (m: toHex (builtins.readFile "${varsDir}/${m}/yggdrasil/publicKey/value")) machines;
in
{
  options.hyper.yggdrasil = {
    restrictPeers = lib.mkOption {
      type = lib.types.bool;
      default = clanDir != null;
      description = "Peer only with the fleet's yggdrasil keys (modules/nixos/yggdrasil/allowed-keys.nix).";
    };
    staticInterfaces = lib.mkOption {
      type = lib.types.nullOr (lib.types.listOf lib.types.str);
      default =
        if clanDir == null then
          null
        else
          lib.filter (
            n: config.networking.wireguard.interfaces ? ${n} || config.systemd.network.netdevs ? "40-${n}"
          ) [ "wg-edi" ];
      defaultText = lib.literalMD "wg-edi where this machine is in it";
      description = ''
        The interfaces on which yggdrasil's plain tcp listener may be reached
        (wireguard only, see this file's header); the firewall drops the rest.
        Empty: no such listener. null: no restriction.
      '';
    };
    extraAllowedPublicKeys = lib.mkOption {
      type = lib.types.listOf (lib.types.strMatching "[0-9a-f]{64}");
      default = [ ];
      description = "Hex public keys of non-fleet nodes that may peer.";
    };
    fleetPublicKeys = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      readOnly = true;
      default = fleetKeys;
      description = "The fleet's yggdrasil public keys (hex), from the clan vars.";
    };
  };

  config = lib.mkMerge [
    (lib.mkIf (cfg.restrictPeers && fleetKeys != [ ]) {
      services.yggdrasil.settings.AllowedPublicKeys = lib.unique (fleetKeys ++ cfg.extraAllowedPublicKeys);
      assertions = [
        {
          assertion = config.services.yggdrasil.package.hyperPeerKeys or false;
          message = "hyper.yggdrasil.restrictPeers needs the patched yggdrasil package (modules/nixos/yggdrasil)";
        }
      ];
    })
    (lib.mkIf (cfg.staticInterfaces != null) {
      networking.nftables.tables.yggdrasil-static = lib.mkIf config.networking.nftables.enable {
        family = "inet";
        content = ''
          chain input {
            type filter hook input priority filter - 10; policy accept;
            ${
              lib.optionalString (cfg.staticInterfaces != [ ])
                "iifname { ${lib.concatMapStringsSep ", " (i: "\"${i}\"") cfg.staticInterfaces} } return"
            }
            tcp dport 6443 counter drop
          }
        '';
      };
      # first in nixos-fw, before clan's accept (inserted in reverse)
      networking.firewall.extraCommands = lib.mkIf (!config.networking.nftables.enable) ''
        ip46tables -I nixos-fw 1 -p tcp --dport 6443 -j DROP
        ${lib.concatMapStringsSep "\n" (
          i: "ip46tables -I nixos-fw 1 -i ${i} -p tcp --dport 6443 -j nixos-fw-accept"
        ) cfg.staticInterfaces}
      '';
    })
  ];
}
