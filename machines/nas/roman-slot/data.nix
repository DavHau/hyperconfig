# Roman's NixOS container slot on nas (docs/roman-nas-slot.md). One switch,
# `live`: false keeps nas exactly as it was (Roman's plain account), plus the
# slot's host key var and the `roman-slot-preseed` tool. true (the cutover
# commit, deployed with a reboot, never live) makes his logins land in the
# slot instead; ../../som/roman-pq-ssh.nix reads the same switch.
{
  live = false;
  # The slot's addresses on casa's LAN (192.168.20.0/24, ULA fd99:a769:4eae::/48).
  # v4 is static in the guest (./guest/configuration.nix), outside the
  # router's DHCP pool (.100-.249) and its reservations; v6 is container
  # slot id 1 (<prefix>::5107:1).
  ipv4 = "192.168.20.12";
  ipv6 = "fd99:a769:4eae::5107:1";
  # Roman's home inside the slot, and where his files live on nas then.
  home = "/home/roman";
  # The path his clients used before (KDE/sshfs); a link to `home` in the slot.
  oldHome = "/pool11/enc/data/home/roman";
  rootDataset = "pool11/enc/slots/roman";
  root = "/var/lib/nixos-containers/roman";
}
