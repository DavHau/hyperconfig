# nas's container slots, the data som (../som/roman-pq-ssh.nix) reads too
# (./container-slots.nix, docs/roman-nas-slot.md). `live`: false keeps nas
# exactly as it was (Roman's plain account) plus the slot's host key var;
# true (the cutover commit, booted, never switched live) runs the slot and
# makes his logins land there.
{
  live = false;
  # The slot's addresses on casa's LAN (192.168.20.0/24, ULA fd99:a769:4eae::/48).
  # v4 is static in the guest (./slots/roman/configuration.nix), outside the
  # router's DHCP pool (.100-.249) and its reservations; v6 is container
  # slot id 1 (<prefix>::5107:1).
  ipv4 = "192.168.20.12";
  ipv6 = "fd99:a769:4eae::5107:1";
  # His home on nas until the cutover (pool11/enc/data), the import's
  # source; inside the slot a link to /home/roman for his clients' paths.
  oldHome = "/pool11/enc/data/home/roman";
}
