# som's boot unlock: ZFS root through vit's Tang (and Tang for vit in
# turn), the self-heal boot gate on it, and the `clan-unlock` target.
{ ... }:
{
  # Boot unlock without a passphrase while vit is up
  # (../../modules/nixos/tang-client.nix), and som serves vit in turn. bam
  # stays out: its root is not encrypted, so its Tang keys would leave with
  # it.
  hyper.tangClient = {
    servers = [ "vit" ];
    interface = "enp6s0";
  };
  hyper.tangServer = { enable = true; interface = "br0"; address = "fe80::7a6e:1"; networkdUnit = "40-br0"; };
  # The boot gate restarts som only while vit's Tang answers (docs/self-heal.md).
  hyper.selfHeal.bootHealth.tangPeers = [ { address = "fe80::7a6e:2"; dev = "br0"; } ];

  # `clan-unlock som`: the initrd at a fixed link-local address, through vit.
  hyper.unlockTarget = {
    address = "fe80::7a6e:1";
    initrdNetwork = "40-enp6s0";
    lanInterface = "br0";
    via = "vit";
  };
}
