# stefan's ssh public keys, the one registry for them. His user module
# (./stefan.nix) and som's stefan-pq container slot
# (machines/som/stefan-pq.nix) import `login`; edi's git user
# (machines/edi/users.nix) takes `thinkpad`, `edi-git` and `github`.
# GitHub: shoutingcatana.
rec {
  # "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIA5PxR4yPCXBhL15II41hBF8V0d9D4ZRmICa3u09nNe8 hauer@MatebookX"
  thinkpad = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIO/PPzetdVPjZhFumovpMO8Wc3BP05bBEbrg+C0iMhDo stefan-thinkpad";
  # github.com/shoutingcatana.keys (fetched 2026-08-19; unchanged 2026-11-16)
  github = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEdIBdPl5ZMBR8JX7noIY+Zpj2nbHhcVFV4LC/3NWc48 shoutingcatana";
  # On edi's git user only (listed there under shoutingcatana since it was
  # added); not on github.com/shoutingcatana.keys today, not a login key.
  edi-git = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBQFA3rj3sI/dPwGjumlHuKbWvkdM0jVyViIhjIpYrLe";
  # His login keys (his account, the stefan-pq slot).
  login = [ thinkpad github ];
}
