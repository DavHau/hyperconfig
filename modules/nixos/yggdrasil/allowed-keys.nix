# Inbound peerings only from fleet machines (security-audit 2026-12-13).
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
# hold, decoded here). Only affects incoming non-multicast peerings:
# outgoing dials and multicast (link-local) peerings are not checked by
# yggdrasil. Undo: hyper.yggdrasil.restrictInboundPeers = false.
# A new machine (or a regenerated key) can dial in only once the others
# are redeployed with its key; multicast peerings work meanwhile.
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
    restrictInboundPeers = lib.mkOption {
      type = lib.types.bool;
      default = clanDir != null;
      description = "Accept incoming (non-multicast) yggdrasil peerings only from the fleet's keys (modules/nixos/yggdrasil/allowed-keys.nix).";
    };
    extraAllowedPublicKeys = lib.mkOption {
      type = lib.types.listOf (lib.types.strMatching "[0-9a-f]{64}");
      default = [ ];
      description = "Hex public keys of non-fleet nodes that may peer in.";
    };
    fleetPublicKeys = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      readOnly = true;
      default = fleetKeys;
      description = "The fleet's yggdrasil public keys (hex), from the clan vars.";
    };
  };

  config = lib.mkIf (cfg.restrictInboundPeers && fleetKeys != [ ]) {
    services.yggdrasil.settings.AllowedPublicKeys = lib.unique (fleetKeys ++ cfg.extraAllowedPublicKeys);
  };
}
