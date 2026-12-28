# The root-held ports of every agent (services.hyperhermes.forwards: the
# dashboard, and what features add) and their per-connection
# owner-checking forwards to the owner's backends.
#
# A loopback port belongs to whoever binds it first, and netfilter gates
# connect(2), never bind(2). While an owner's backend is down, another
# uid could bind its port and receive whatever a client sends there. So
# clients (nginx, the owner) never dial a backend: they dial a port root
# holds for the whole uptime, and the forward refuses a backend another
# uid bound (tcp-owner-bridge.rs).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.hyperhermes;
  hlib = import ../../lib/core.nix { inherit lib; };

  # Static top-level option keys only (see agents.nix). An agent gets the
  # forwards whose enabledFor admits it.
  forEachForward =
    f:
    lib.mkMerge (
      lib.concatLists (
        lib.mapAttrsToList (
          user: _: lib.mapAttrsToList (f user) (lib.filterAttrs (_: fwd: fwd.enabledFor user) cfg.forwards)
        ) cfg.agents
      )
    );

  # Who may bind a backend port: only its owner. The root-held port and the
  # bridge's owner check keep another uid's listener from getting a byte,
  # but a listener squatting a stopped backend's port would keep the real
  # backend from binding (an on-demand dashboard is stopped most of the
  # time), so the agent's dashboard, apps and hermes-notify would stay down.
  # So every agent's processes are denied the forwards' backend windows
  # (base + the agents' uid span) except their own ports. cgroup bind hooks
  # (systemd.resource-control(5), SocketBindDeny=): they cover the agent's
  # units, whose tools are children, and its user slice (user@<uid>, so
  # `systemd-run --user`, and its login sessions). Allow in a child cgroup
  # cannot lift a parent's deny, so each unit carries the full set. Every
  # other unit that runs as an agent applies services.hyperhermes.
  # backendBindRules too (asserted below: a new one cannot forget it). A
  # transient unit root makes as an agent (`systemd-run --uid=<agent>`)
  # must run in user-<uid>.slice or carry the rules itself.
  # Only on a host with an on-demand backend: an always-on one holds its
  # port but for a restart, as before.
  onDemandHost = lib.any (a: a.dashboardIdleExit != null) (lib.attrValues cfg.agents);
  bindRulesFor =
    user:
    if !(onDemandHost && cfg.agents ? ${user}) then
      { }
    else
    let
      own = lib.filterAttrs (_: fwd: fwd.enabledFor user) cfg.forwards;
      uidsOf = fwd: map (u: cfg.agents.${u}.uid) (lib.filter fwd.enabledFor (lib.attrNames cfg.agents));
      window =
        fwd:
        let
          uids = uidsOf fwd;
        in
        "tcp:${toString (fwd.backendBase + lib.foldl' lib.min (lib.head uids) uids)}-${
          toString (fwd.backendBase + lib.foldl' lib.max (lib.head uids) uids)
        }";
    in
    {
      SocketBindDeny = map window (lib.filter (fwd: uidsOf fwd != [ ]) (lib.attrValues cfg.forwards));
      SocketBindAllow = lib.mapAttrsToList (
        _: fwd: "tcp:${toString (fwd.backendBase + cfg.agents.${user}.uid)}"
      ) own;
    };
  # Units that run as an agent without the rules (asserted empty).
  unboundUnits = lib.filter (
    n:
    let
      sc = config.systemd.services.${n}.serviceConfig;
    in
    (
      cfg.agents ? ${toString (sc.User or "")}
      || lib.elem (toString (sc.User or "")) (map (a: toString a.uid) (lib.attrValues cfg.agents))
    )
    && (sc.SocketBindDeny or [ ]) == [ ]
  ) (lib.attrNames config.systemd.services);
  bindSection =
    rules:
    lib.concatStringsSep "\n" (
      lib.concatLists (lib.mapAttrsToList (k: vs: map (v: "${k}=${v}") vs) rules)
    );
in
{
  # Each agent's root-held ports are local endpoints it is handed.
  options.services.hyperhermes.backendBindRules = lib.mkOption {
    internal = true;
    readOnly = true;
    type = lib.types.functionTo (lib.types.attrsOf (lib.types.listOf lib.types.str));
    default = bindRulesFor;
    description = ''
      Agent name -> the SocketBindDeny/SocketBindAllow settings every unit
      that runs as that agent carries (above); nothing for another user.
      Merge it into the unit's serviceConfig.
    '';
  };
  options.services.hyperhermes.agents = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule (
        { name, ... }:
        {
          config.localEndpoints = lib.mapAttrs' (
            fname: fwd:
            lib.nameValuePair "forward-${fname}" {
              port = fwd.portFor name;
              owner = "root";
            }
          ) (lib.filterAttrs (_: fwd: fwd.enabledFor name) cfg.forwards);
        }
      )
    );
  };

  config = lib.mkIf (cfg.agents != { }) {
    # Every unit that runs as an agent carries the bind rules (above).
    assertions = [
      {
        assertion = !onDemandHost || unboundUnits == [ ];
        message = "services.hyperhermes: every unit with User=<agent> must merge services.hyperhermes.backendBindRules <agent> into its serviceConfig (forwards.nix); missing: ${lib.concatStringsSep ", " unboundUnits}";
      }
    ];
    # Runs as the owner: the bridge derives the backend port from its own
    # uid. One instance per connection. No backend is a refusal and ends the
    # instance cleanly: a client that keeps retrying must not make a failed
    # unit per attempt. Another uid's backend exits non-zero, and
    # CollectMode unloads that failed instance instead of keeping it in
    # `systemctl --failed`. Both stay in the journal.
    # A dial to a paused agent's port never gets here (./paused.nix).
    #
    # A backend started on demand (startUnitFor: the dashboard with
    # dashboardIdleExit) is upheld by every connection: systemd starts its
    # unit (a no-op while it runs) and the bridge after that start job,
    # and starts it again should it stop while the connection lasts (one
    # that arrives while the backend is on its way out after an idle exit
    # brings it straight back). The bridge waits for the port meanwhile.
    # Not Requires/BindsTo: a stop of the backend must not stop the
    # bridges. A deliberate stop while connections are open is undone at
    # once, as it would be by their next request anyway. A connection lasts
    # only as long as the backend keeps it: the bridge ends when the
    # backend closes, so an idle keep-alive client does not uphold a
    # backend that exited idle.
    systemd.services = lib.mkMerge [
      (lib.mkMerge (
        lib.mapAttrsToList (user: _: {
          "hermes-agent-${user}".serviceConfig = bindRulesFor user;
          "hermes-dashboard-${user}".serviceConfig = bindRulesFor user;
        }) cfg.agents
      ))
      (forEachForward (
      user: name: fwd:
      let
        startUnit = fwd.startUnitFor user;
        waitSecs = if startUnit != null then 120 else fwd.waitSecs;
      in
      {
        "hermes-${name}-fwd-${user}@" = {
          description = "${fwd.label} forward for ${user}";
          upholds = lib.optional (startUnit != null) startUnit;
          after = lib.optional (startUnit != null) startUnit;
          environment = lib.optionalAttrs (waitSecs != 0) {
            HERMES_BRIDGE_WAIT_SECS = toString waitSecs;
          };
          serviceConfig = {
            User = user;
            ExecStart = "${cfg.tcpOwnerBridge}/bin/hermes-tcp-owner-bridge ${toString fwd.backendBase}";
          }
          // hlib.bridgeStdio
          // bindRulesFor user;
          unitConfig.CollectMode = "inactive-or-failed";
        };
      }
      ))
    ];

    # The user slice through a drop-in of its own: a slices entry would
    # replace the upstream template's instance (the hardening drop-in on
    # user@<uid> in agents.nix does the same).
    systemd.packages = lib.optionals onDemandHost (lib.mapAttrsToList (
      user: a:
      pkgs.writeTextDir "etc/systemd/system/user-${toString a.uid}.slice.d/hyperhermes-bind.conf" ''
        [Slice]
        ${bindSection (bindRulesFor user)}
      ''
    ) cfg.agents);

    # The iptables owner-match gates (firewall.nix) decide who may dial.
    #
    # nginx opens one connection per request (no upstream keepalive), so
    # every request to a dashboard is one activation here, and anyone on
    # the internet can send those. The trigger limit (default 200
    # activations per 2s) would put the socket into the failed state for
    # good on a burst; TriggerLimitIntervalSec=0 disables it (systemd.socket(5)).
    # The poll limit (default for Accept=yes: 150 polling events per 2s,
    # each accepted connection one) pauses accepting for the rest of the
    # window, for every client. nginx lets one client network burst 500
    # requests at once and then 50 a second per host
    # (the public dashboards), so two clients at their limit
    # would pause the socket for everyone. PollLimitBurst=2000 per 2s
    # (1000 a second) holds the bursts of three client networks plus their
    # steady rate; only a flood spread over many networks hits it, and then
    # it only slows down (systemd.socket(5)).
    #
    # MaxConnections bounds the bridges running at once (one process
    # each); above it systemd refuses new connections (502) until one
    # ends, the socket keeps listening. A dashboard tab holds a handful of
    # long-lived websockets and streams; nginx allows one client network
    # at most 128 requests in flight per host, and all of them together
    # 384 (the public dashboards), so nginx never holds every
    # slot: 128 stay for the owner's own dialers, while the cap still
    # bounds what a flood spread over many networks can spawn.
    systemd.sockets = forEachForward (
      user: name: fwd: {
        "hermes-${name}-fwd-${user}" = {
          description = "${fwd.label} forward socket for ${user}";
          wantedBy = [ "sockets.target" ];
          listenStreams = [ "127.0.0.1:${toString (fwd.portFor user)}" ];
          socketConfig = {
            Accept = true;
            TriggerLimitIntervalSec = 0;
            PollLimitIntervalSec = "2s";
            PollLimitBurst = 2000;
            MaxConnections = 512;
          };
        };
      }
    );
  };
}
