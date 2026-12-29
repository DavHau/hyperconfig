# Paths, ports and the firewall chain of the agents, as plain functions of
# the agent's name. The core module derives everything from them, and a
# consumer that has to name an agent's port or unit without evaluating the
# host (a mullvad rule, a test, another machine) takes them from
# `hyperhermes.lib`, so the numbers live in one place.
#
# The names are what the running machine knows (unit names, directories,
# the iptables chain): changing one moves an agent's state or orphans a
# rule on a deployed host.
{ lib }:
rec {
  # Per agent a root 0711 directory, so the owner's units can traverse it,
  # holding the owner's 0700 state directory.
  stateRoot = "/var/lib/hermes";
  baseDir = user: "${stateRoot}/${user}";
  stateDir = user: "${baseDir user}/state";
  # A lockedConfig agent's HERMES_HOME, the owner's 0700 directory
  # directly in the root one: hermes wants its home to be the owner's,
  # and here the owner cannot rename it away and put another in its place
  # (core's locked-config.nix).
  lockedHermesHome = user: "${baseDir user}/home";

  # Root's copies of an agent's Nix skill roots, one directory per root
  # (core's agents.nix, hermes-skills-<name>): config.yaml names these
  # rather than the store paths, so a skill edit leaves it unchanged.
  skillsRoot = "/var/lib/hyperhermes-skills";
  skillsDir = user: "${skillsRoot}/${user}";

  # A service run on every change of a path, also one made during its run.
  watchedPath = import ./watched-path.nix { inherit lib; };

  # nginx passing TLS on unopened by name, next to the host's own vhosts.
  sniRouter = import ./sni-router.nix { inherit lib; };

  # The agent's directory in the owner's home, and its working directory.
  hermesDir = user: "/home/${user}/hermes";
  workspace = user: "${hermesDir user}/workspace";

  # The long-running system units that run as the agent's uid: core's
  # gateway and dashboard, and the browser feature's Camofox server (which
  # an agent with browser.enable = false does not have).
  agentUnits = user: [
    "hermes-agent-${user}"
    "hermes-dashboard-${user}"
    "hermes-camofox-${user}"
  ];

  # iptables chain of the owner-only loopback gates (the core firewall).
  # Features append their own gates to it. The name predates this flake
  # and stays: it is the live chain on deployed hosts.
  chain = "hermes-native";

  # A u32 identity from the USERNAME, so the public port is known at eval
  # time without a pinned uid.
  identityHash =
    user:
    lib.fromHexString (
      builtins.substring 0 8 (builtins.hashString "sha256" (user + (portHashSalt.${user} or "")))
    );

  # A name whose hash lands on another agent's port in the 1000-port
  # windows (the core options assert none does) gets a fixed suffix here,
  # hashed with it. This moves only that agent's ports; widening the
  # windows would move every agent's. Never change or drop an entry: it
  # moves that agent's ports on deployed hosts.
  portHashSalt = {
    amunsen = "#1"; # "amunsen" alone collides with "j"
  };

  # Root-held 127.0.0.1 port of a user's dashboard. Clients (nginx, the
  # owner) dial it; a per-connection owner-checking forward bridges it to
  # the backend below.
  dashboardPortFor = user: 22100 + lib.mod (identityHash user) 1000;

  # The dashboard backend the owner binds on loopback: base + uid. The
  # window sits below the kernel's ephemeral range for every normal uid,
  # so an outbound connection never squats a backend (the core options
  # assert it).
  dashboardBackendBase = 20000;

  # Lower bound of the kernel's ephemeral port range on a machine, from
  # its sysctl (the kernel default 32768 if unset). A backend port in that
  # range could be the source port of the bridge's own dial while the
  # backend is down: the kernel then connects the socket to itself
  # (simultaneous open), owned by the owner, and the bridge's owner check
  # passes. Every bridged backend window must stay below it (asserted for
  # each forward, and by every feature with a window of its own). An
  # assertion rather than ip_local_reserved_ports: out of the range, a
  # window needs no runtime state, and a uid that would push it in fails
  # the build instead of silently relying on a sysctl applied after boot.
  ephemeralPortLow =
    sysctl:
    let
      range = sysctl."net.ipv4.ip_local_port_range" or null;
    in
    if range == null then
      32768
    else
      lib.toInt (
        lib.head (
          lib.filter (s: s != "") (
            lib.splitString " " (builtins.replaceStrings [ "\t" ] [ " " ] (toString range))
          )
        )
      );

  # The browser feature's per-agent Camofox server, on the same scheme: a
  # root-held port per agent, bridged to a backend the owner binds at
  # base + uid. Both windows sit above the dashboard's.
  camofoxPortFor = user: 23100 + lib.mod (identityHash user) 1000;
  camofoxBackendBase = 24000;
  camofoxDir = user: "${stateDir user}/camofox";

  # Where a sign-in's code comes back to hermes: its own login, an MCP
  # server's and a gateway connection's OAuth (hermes_cli v1.1.0:
  # dashboard_auth/routes.py, web_routers/mcp.py, gateway_connections_oauth.py).
  signInCallbackLocation = "~ ^/(auth/callback$|api/mcp/oauth/callback/|webapp/gateway-connections/oauth/callback$)";
  # For the location a sign-in's code arrives at. nginx's error log quotes the
  # query, and the Referer of the page's next request, which would be the
  # callback's address. A vhost with add_headers of its own repeats them there:
  # this one replaces them (`add_header_inherit merge` would keep them, but the
  # gixy of this flake's nixpkgs does not know it and fails the build).
  signInCallbackConfig = ''
    error_log stderr emerg;
    add_header Referrer-Policy strict-origin always;
  '';
  # The dashboard REST reads that are big and re-read on every reconnect
  # or session change: a session's history pages, the session lists and the
  # sidebar slices (100-450 KB of JSON each on a long-lived agent, 4-7x
  # smaller gzipped). Anchored nginx regex; the dashboards' vhosts
  # (../modules/dashboards) and infra-space's compress exactly these.
  # SSE and websockets never match, so they stay unbuffered.
  compressedJsonLocation = "~ ^/api/(sessions(/[^/]+/messages)?|profiles/sessions(/sidebar)?)$";
  # Its nginx body: refuse other sites' fetches (the BREACH length oracle
  # needs the victim's browser to fetch the body again and again on the
  # attacker's cue, and a JSON endpoint is never a page) and gzip the JSON.
  compressedJsonConfig = ''
    if ($http_sec_fetch_site ~ "^(cross-site|same-site)$") {
      return 403 "Refused: a request from another site.\n";
    }
    gzip on;
    gzip_proxied any;
    gzip_comp_level 5;
    gzip_min_length 0;
    gzip_types application/json;
    gzip_vary on;
  '';

  # serviceConfig of every unit that runs hermes-tcp-owner-bridge: the
  # accepted connection is its stdin; stderr goes to the journal, or a
  # refusal would go to the dialer. One line per refusal: systemd's own
  # "Started" and "Deactivated" for each connection are info and dropped,
  # the bridge's line is raised to notice so that it stays (journald's rate
  # limit is per unit, and every connection is a new one).
  bridgeStdio = {
    StandardInput = "socket";
    StandardError = "journal";
    SyslogLevel = "notice";
    LogLevelMax = "notice";
  };
}
