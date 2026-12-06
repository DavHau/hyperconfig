{ ... }:

{
  imports = [
    ../../modules/nixos/dyndns-porkbun.nix
  ];

  services.porkbun.ipv4Entries = [
    "bruch-bu.de/A/wg-casa"
    "bruch-bu.de/A/nas"
  ];

  # No AAAA: nas has only ULA IPv6 (the casa router does NAT6), so the
  # dyndns client would publish the router's own address, which forwards
  # nothing inbound; IPv6 clients then hang on ssh/sshfs/wireguard until
  # the TCP timeout. Delete the stale records until nas gets a global v6.
  services.porkbun.absentEntries = [
    "bruch-bu.de/AAAA/wg-casa"
    "bruch-bu.de/AAAA/nas"
  ];
}
