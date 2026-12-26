# The data model and nftables renderers of the per-owner local-port gates
# (`meta skuid`) on multi-tenant hosts: one entry type for "this TCP port
# on this host, answered by this owner" and the rules both sides render
# from it, so every gate grants by the same data and names. Users:
#   - ./infra-space/default.nix: `hyper.infraSpace.toGuestPortsFor.<user>`,
#     host accounts admitted to guest ports (client side: the connecting
#     socket's uid; the guest's listener is in another network namespace,
#     so `owner` stays null there),
#   - ./zt-eu-lan-guard/default.nix: `noLan.localPorts` and
#     `noLan.localPortsFor.<user>`, the local ports a noLan user may open,
#     each checked against its `owner` on the server's SYN-ACK.
# Per-user grants are `<scope>PortsFor.<user> = [ entry ]` in both.
# The simpler single-port shape, "only these accounts (and root) may dial
# this loopback port", is `allowOnlyRules`: ./ollama.nix
# (`hyper.ollama.allowedUsers`) and ./monitoring-client.nix
# (`hyper.monitoringClient.uiUsers`), ./atproto-pds (nginx only),
# ./jackett, ./headwind-mdm. A service's own backend ports, "only these
# dial, only its owner answers", are `ownedPortRules` (or its halves
# `dialRules`/`answerOnlyRules`): ./webtor, ./subtitle-ai,
# ./nuvio-addon, ./hycanvas.
# Ports on a veth or mesh address, for clients off this host and local root
# only, are `rootOnlyRule`: ./infra-space/agent-tools.nix, ./voice-gateway.
# A plain function (`import ./loopback-gate.nix { inherit lib; }`), no
# options of its own.
{ lib }:
let
  dynamicRange = "61184-65519";
  ports = entries: lib.unique (map (e: toString e.port) entries);
  set = xs: if lib.length xs == 1 then lib.head xs else "{ ${lib.concatStringsSep ", " xs} }";
in
rec {
  # One local TCP port and who must listen there.
  portType = lib.types.submodule {
    options = {
      port = lib.mkOption {
        type = lib.types.port;
        description = "TCP port on this host's own addresses (or the guest's, for a container gate).";
      };
      owner = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = ''
          Account (static uid) whose listener must answer; null: any. Null
          only for privileged ports (below 1024) or a daemon without a
          static uid: while the daemon is down, any account could bind an
          unprivileged port and receive these users' connections.
        '';
      };
      dynamicUser = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          The listener is a systemd DynamicUser service: its uid must be in
          systemd's dynamic range (61184-65519), which no login account
          holds. Instead of `owner`.
        '';
      };
    };
  };

  # nft uid (or range) an entry's listener must have; null: unchecked.
  ownerMatch =
    uidOf: e:
    if e.dynamicUser then
      dynamicRange
    else if e.owner != null then
      uidOf e.owner
    else
      null;

  # Client side: `uid` may open these ports (output chain, original
  # direction). One rule per user; [] for no entries.
  clientRules =
    uid: entries:
    lib.optional (entries != [ ]) "meta skuid ${uid} tcp dport ${set (ports entries)} return";

  # Server side: the SYN-ACK of an admitted connection comes from these
  # ports, owned ones by port . uid, the rest by port; `prefix` narrows
  # them (to one client's ct label).
  answerRules =
    uidOf: prefix: entries:
    let
      owned = lib.filter (e: ownerMatch uidOf e != null) entries;
      anyOwner = lib.filter (e: ownerMatch uidOf e == null) entries;
    in
    lib.optional (owned != [ ])
      "${prefix}tcp sport . meta skuid { ${
        lib.concatStringsSep ", " (lib.unique (map (e: "${toString e.port} . ${ownerMatch uidOf e}") owned))
      } } return"
    ++ lib.optional (anyOwner != [ ]) "${prefix}tcp sport { ${lib.concatStringsSep ", " (ports anyOwner)} } return";

  # Output-chain rules resetting every connection to loopback `port` whose
  # socket is not owned by root or one of `users` (pinned uids; `where`
  # names the option in the error). Lines, for an `output` filter chain.
  allowOnlyRules =
    {
      config,
      where,
      port,
      users,
    }:
    let
      uids = lib.concatStringsSep ", " (lib.unique ([ "0" ] ++ map (pinnedUid config where) users));
    in
    [
      "ip daddr 127.0.0.0/8 tcp dport ${toString port} meta skuid != { ${uids} } reject with tcp reset"
      "ip6 daddr ::1 tcp dport ${toString port} meta skuid != { ${uids} } reject with tcp reset"
    ];

  # Output-chain rule: of this host's sockets, only root's may open
  # `portList` on `address` (IPv4 or IPv6), an address of this host whose
  # listeners serve a container or another machine. Local users would reach
  # it over lo, past the input rules that admit those clients.
  rootOnlyRule =
    { address, portList }:
    "${if lib.hasInfix ":" address then "ip6" else "ip"} daddr ${address} tcp dport { ${
      lib.concatMapStringsSep ", " toString portList
    } } ct state new meta skuid != 0 reject with tcp reset";

  # Output-chain rules for loopback `portList` a service owns, in two halves
  # (`ownedPortRules` = both): `dialRules`, only root and `dialers` may
  # open them (SYN reset otherwise), and `answerOnlyRules`, only `owner`'s
  # socket may answer (accept-then-drop on the SYN-ACK: a SYN-cookie
  # SYN-ACK has no socket, hence no skuid, so it must fall through to the
  # drop, not past a "!=" match). A listener another account binds while
  # the service is down gets no handshake. Lines, for an `output` filter
  # chain; accounts need pinned uids (`where` names the caller).
  dialRules =
    {
      config,
      where,
      portList,
      dialers,
    }:
    [
      ''oifname "lo" tcp dport ${set (lib.unique (map toString portList))} tcp flags syn / syn,ack meta skuid != { ${
        lib.concatStringsSep ", " (lib.unique ([ "0" ] ++ map (pinnedUid config where) dialers))
      } } reject with tcp reset''
    ];
  answerOnlyRules =
    {
      config,
      where,
      portList,
      owner,
    }:
    let
      match = ''oifname "lo" tcp sport ${set (lib.unique (map toString portList))} tcp flags syn,ack / syn,ack'';
    in
    [
      "${match} meta skuid ${pinnedUid config where owner} accept"
      "${match} drop"
    ];
  ownedPortRules =
    args@{
      config,
      where,
      portList,
      owner,
      dialers,
    }:
    dialRules (removeAttrs args [ "owner" ]) ++ answerOnlyRules (removeAttrs args [ "dialers" ]);

  # Account name -> its uid as nft text; throws naming `where` if unpinned.
  pinnedUid =
    config: where: n:
    let
      u = config.users.users.${n}.uid;
    in
    if u == null then throw "${where}: ${n} has no pinned uid" else toString u;

  # Assertions every user of the model shares: unprivileged ports name
  # their owner, owners have static uids.
  assertions =
    { config, where }:
    entries:
    map (e: {
      assertion = e.owner != null || e.dynamicUser || e.port < 1024;
      message = "${where}: port ${toString e.port} is unprivileged: set its owner (or dynamicUser).";
    }) entries
    ++ map (o: {
      assertion = config.users.users ? ${o} && config.users.users.${o}.uid != null;
      message = "${where}: owner '${o}' needs a static uid.";
    }) (lib.unique (lib.filter (o: o != null) (map (e: e.owner) entries)));
}
