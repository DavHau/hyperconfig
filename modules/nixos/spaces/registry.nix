# The named agent spaces (./default.nix): which machines run each, the
# port on that machine's yggdrasil address that reaches the space's sshd,
# its veth subnet and its ids. Plain data: the host (./default.nix) and
# Dave's desktops (./client.nix: launchers, pinned host keys, herdr
# machines) read it, never another machine's evaluated config.
#
#   machines  where the space runs, each its own container and home with
#             the same index, ports and ids; the first is its primary (the
#             one its published apps are on, ./publish.nix). Identities
#             meant to be the same on every machine are shared clan vars
#             (./geninf-space.nix).
#   index     the veth subnet: v4 10.235.0.<4i>/30 (this host .<4i+1>,
#             the guest .<4i+2>), v6 fd23:5ace:0:<i>::/64 (::1, ::2).
#             0 is infra-space's (10.235.0.0/30, fd23:5ace::/64).
#             The isolated hermes desktops have their own ladder in
#             10.235.1 (index in ../dave-desktop/apps.nix).
#   sshPort   2222 is the unlock initrd's sshd, 2223 infra-space's
#             (../infra-space/members.nix), 2227 the asof-agents slot's
#             (./slots.nix), 2228 agave-fleet's, 2229 agave-roman's; next
#             free 2230.
#   owners    pocket-id accounts that open the space's published apps
#             (https://<port>.<name>.davhau.fyi/, ./publish.nix): the clan
#             inventory puts them in the group space-<name>; default dave.
#   uid       the guest user's uid and gid (it owns the space's home on
#             the host); proxyUid the host's sshd forwarder. Id ladder in
#             ../vault-ids.nix; no host user has either.
#
# The guest's user is the space's name; its container is named after the
# space too (at most 12 characters: the host's veth is ve-<name>).
#
# Retired slots, never reused: index 2, sshPort 2225, uids 1207/1208
# (the agave space, merged into geninf-space 2026-11-11); index 3,
# sshPort 2226, uids 1220/1221 (agave-host, Dave's first self-hosted
# Agave, replaced by agave-fleet 2026-12). geninf-space
# took over gi-infra's slot (index 1, 2224, 1205/1206) with its keys.
{
  geninf-space = {
    machines = [
      "som"
      "amy"
    ];
    index = 1;
    sshPort = 2224;
    uid = 1205;
    proxyUid = 1206;
    owners = [ "dave" ];
  };
  # Dave's self-hosted Agave (./agave), at https://agave.davhau.com
  agave-fleet = {
    machines = [ "som" ];
    index = 4;
    sshPort = 2228;
    uid = 1235;
    proxyUid = 1236;
    owners = [ "dave" ];
  };
  # Roman's (./agave, docs/agave-roman.md), at https://agave-roman.davhau.com.
  # `owners` are the published window's, which is off; Dave runs the space.
  agave-roman = {
    machines = [ "som" ];
    index = 5;
    sshPort = 2229;
    uid = 1240;
    proxyUid = 1241;
    owners = [ "dave" ];
  };
}
