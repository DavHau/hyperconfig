# The agents' browser: per agent a camofox-browser server driving a
# headful Camoufox (anti-detect Firefox over Juggler, no CDP), behind
# hermes' browser_* tools. Since hermes v0.23.0 those are the official
# `camofox` plugin (Camofox left core), with hyperhermes' downloads and
# captcha tools added (../../pkgs/hermes-camofox-plugin), linked into each
# agent's $HERMES_HOME/plugins and enabled here; its tools form the
# `camofox` toolset, on by default on every platform. browser_vault
# (core's `browser` toolset) fills the Camofox tab through the plugin's
# page backend.
#
# Core's own browser is off for these agents: agent.disabled_toolsets
# names browser-use (browser_exec, a local Chromium) and browser-cdp
# (browser_cdp, browser_dialog), as v0.22.5 dropped browser_exec in
# Camofox mode. Not `browser`: that would take browser_vault too, which
# is what hermes' one-time left-core conversion of a Camofox home writes
# into config.yaml (hermes_cli/left_core_migration.py
# _turn_off_replaced); this managed key wins over it.
#
# The vault's page backend is accepted only from a plugin bundled with
# hermes or installed from its catalog at tier official/verified, read
# from the installer's record plugins/.install-metadata.json
# (hermes_cli/plugins_cmd_catalog.py login_backend_provenance_error).
# preStart writes that record for the link (the plugin's
# passthru.installRecord). The agent owns that file, as any installer
# record; the gate is no boundary against the agent itself.
#
# Per agent, as the agent's uid:
#   - the server binds 127.0.0.1:<camofoxBackendBase + uid>; the agent
#     dials its root-held port (hyperhermes.lib), bridged per connection
#     by core's owner-checking forward (services.hyperhermes.forwards),
#     which also starts the server on first use; both ports are owner-only
#     (core's firewall),
#   - every route but /health needs the agent's access key, generated
#     once into a 0600 file in the agent's 0700 state dir,
#   - the profile store (cookies and storage of hermes' stable per-agent
#     userId, so a cleared Cloudflare or Akamai check carries over) lives
#     next to it; subagents and cron runs browse in contexts of their own
#     (task-contexts.patch of the plugin), bounded by browser.limits,
#   - Camoufox draws on an Xvfb that camofox-browser starts with the
#     browser and kills with it (5 idle minutes), so the display costs
#     memory only while the agent browses. Its socket lives only in the
#     unit's private /tmp; the abstract socket is off (pkgs/camofox-browser),
#   - camoufox-js's cache ($HOME/.cache/camoufox: version.json plus links
#     into the Camoufox store path) follows a Camoufox bump by itself
#     (pkgs/camofox-browser/external-cache.patch); a browser that still
#     cannot start is reported by /health and the routes and, after 5
#     minutes, fails the unit (launch-failure.patch).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.hyperhermes;
  hlib = import ../../lib/core.nix { inherit lib; };
  lim = cfg.browser.limits;

  # Its own build, older than web-extract's (the file says why).
  # camofox-browser 1.19.0 downloads 152.0.4-beta.30 for itself
  # (lib/camoufox-download.js), but its camoufox-js 0.11.5 runs 156 as
  # well, and 152 can drop a humanized mouse event on the content's top
  # row and then hold every later mouse event of the browser behind it
  # (Camoufox #751/#752, fixed in 156.0.1-beta.36).
  camoufox = pkgs.callPackage ../../pkgs/camofox-browser/camoufox.nix { };
  camofox = pkgs.callPackage ../../pkgs/camofox-browser { };
  plugin = pkgs.callPackage ../../pkgs/hermes-camofox-plugin { };
  # Seconds a navigation waits for a challenge interstitial to clear,
  # ticking Cloudflare's Turnstile box when it draws one; non-zero also
  # launches Camoufox with disable_coop so that click reaches the frame
  # (pkgs/camofox-browser/challenge-wait.patch).
  challengeWait = 30;
  # A navigation route's budget is NAVIGATE_TIMEOUT_MS + the challenge
  # wait + 5 s (patch); the plugin gives a navigate 60 s
  # (camofox_tools.py, _navigate_tab).
  navigateTimeout = 20;

  keyFile = user: "${hlib.camofoxDir user}/access-key";

  # Both the server and the agent run this before they read the key, in
  # either order: the first link wins, the loser's copy is dropped.
  ensureKey =
    user:
    pkgs.writeShellScript "hermes-camofox-key" ''
      set -eu
      umask 0077
      key=${keyFile user}
      [ -s "$key" ] && exit 0
      ${pkgs.coreutils}/bin/mkdir -p ${hlib.camofoxDir user}
      ${pkgs.coreutils}/bin/od -An -N32 -tx1 /dev/urandom | ${pkgs.coreutils}/bin/tr -d ' \n' > "$key.$$"
      ${pkgs.coreutils}/bin/ln "$key.$$" "$key" 2>/dev/null || true
      ${pkgs.coreutils}/bin/rm -f "$key.$$"
    '';

  serve =
    user:
    pkgs.writeShellScript "hermes-camofox" ''
      set -eu
      CAMOFOX_ACCESS_KEY=$(${pkgs.coreutils}/bin/cat ${keyFile user})
      CAMOFOX_PORT=$((${toString hlib.camofoxBackendBase} + $(${pkgs.coreutils}/bin/id -u)))
      export CAMOFOX_ACCESS_KEY CAMOFOX_PORT
      exec ${lib.getExe camofox}
    '';

  # The unit counts as started once the server listens, so the first
  # forwarded connection does not race the bind.
  awaitListen = pkgs.writeShellScript "hermes-camofox-ready" ''
    port=$((${toString hlib.camofoxBackendBase} + $(${pkgs.coreutils}/bin/id -u)))
    for _ in $(${pkgs.coreutils}/bin/seq 100); do
      (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null && exit 0
      ${pkgs.coreutils}/bin/sleep 0.2
    done
    exit 1
  '';

  # The agents with the web tools (./options.nix).
  browserAgents = lib.filterAttrs (_: a: a.browser.enable) cfg.agents;
  forEachUser = f: lib.mkMerge (lib.mapAttrsToList (user: _: f user) browserAgents);
  # Plus the servers of plain system users for a client elsewhere
  # (browser.extraServers, ./options.nix).
  extra = cfg.browser.extraServers;

  # Agents are in `users`; an extra server's user keeps its own group.
  groupOf = user: if browserAgents ? ${user} then "users" else config.users.users.${user}.group;

  # The server of `user` (an agent, or an extra server's system user).
  serverUnit =
    user:
    let
      dir = hlib.camofoxDir user;
    in
    {
      description = "Camofox browser server of ${if browserAgents ? ${user} then "hermes agent " else ""}${user}";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      unitConfig.RequiresMountsFor = [ (hlib.stateDir user) ];
      environment = {
        HOME = dir;
        NODE_ENV = "production";
        CAMOFOX_BIND_HOST = "127.0.0.1";
        CAMOUFOX_EXECUTABLE = "${camoufox}/lib/camoufox/camoufox";
        # Otherwise uBlock is downloaded at every browser launch.
        CAMOFOX_DISABLE_DEFAULT_ADDONS = "1";
        CAMOFOX_PROFILE_DIR = "${dir}/profiles";
        CAMOFOX_CHALLENGE_WAIT_MS = toString (challengeWait * 1000);
        NAVIGATE_TIMEOUT_MS = toString (navigateTimeout * 1000);
        # Contexts (camofox userIds): the agent's persistent one plus one
        # per browsing subagent or cron run and per residential task
        # (pkgs/hermes-camofox-plugin/task-contexts.patch). Past the cap a
        # new context is refused (503), never another task's taken.
        MAX_SESSIONS = toString lim.maxContexts;
        MAX_TABS_PER_SESSION = toString lim.maxTabsPerContext;
        MAX_TABS_GLOBAL = toString lim.maxTabs;
        # An idle context closes after 10 minutes (its storage is saved; a
        # task's own is deleted at task end or by the task-contexts plugin).
        SESSION_TIMEOUT_MS = "600000";
        # A tab idle that long closes too (upstream: 5 minutes, shorter than
        # a user takes to answer a question or approve a payment mid-task).
        TAB_INACTIVITY_MS = "600000";
        # Firefox closes after 5 idle minutes; the server stays.
        BROWSER_IDLE_TIMEOUT_MS = "300000";
        # Restarting Firefox drops every task's pages: well under MemoryMax,
        # but not before the contexts' working set fits.
        BROWSER_RSS_RESTART_THRESHOLD_MB = toString (lim.memoryMaxMB * 4 / 5);
        # A browser that kept failing to launch for 5 minutes ends the
        # server with 3 (pkgs/camofox-browser/launch-failure.patch): the
        # unit shows failed (RestartPreventExitStatus below) instead of
        # active while every call fails. The agent's next connection
        # starts it again, so under steady use it flips between the two;
        # the agent sees the launch error in every failing call.
        CAMOFOX_LAUNCH_FAILURE_EXIT_MS = "300000";
      }
      # hermes' browser_solve_captcha: the captcha plugin
      # (pkgs/camofox-browser) runs CaptchaKraken's engine, which reads
      # each challenge with this model.
      // lib.optionalAttrs (cfg.browser.captchaSolver.baseUrl != null) {
        VLLM_BASE_URL = cfg.browser.captchaSolver.baseUrl;
        CAPTCHA_LORA_NAME = cfg.browser.captchaSolver.model;
      }
      # Only for userIds ending in -residential-<cc> (the residential
      # plugin, ./residential-proxy.nix); every other context stays direct.
      // lib.optionalAttrs (cfg.browser.residentialProxy.url != null && browserAgents ? ${user}) {
        RESIDENTIAL_PROXY_URL = cfg.browser.residentialProxy.url;
      };
      # Xvfb for the headful browser; camoufox-js finds it with `which`.
      path = [
        pkgs.xvfb
        pkgs.which
      ];
      serviceConfig = {
        User = user;
        Group = groupOf user;
        UMask = "0077";
        ExecStartPre = ensureKey user;
        ExecStart = serve user;
        ExecStartPost = awaitListen;
        # SIGTERM to the server only: it saves the profile's cookies
        # from the live browser, then closes it. Signalled together,
        # Firefox would be gone before the save.
        KillMode = "mixed";
        Restart = "on-failure";
        RestartPreventExitStatus = 3;
        RestartSec = 5;
        MemoryMax = "${toString lim.memoryMaxMB}M";
        TasksMax = 1024;
        # By weight, never a quota: idle cores stay usable.
        CPUWeight = 50;
        # Holds the Xvfb socket: other uids cannot reach the display.
        # Also where the server keeps downloads (os.tmpdir(), for
        # hermes' browser_downloads): the last 20 per tab, deleted
        # with their tab or session, and all of them when the unit
        # stops. A tmpfs /tmp would count them against MemoryMax.
        PrivateTmp = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ReadWritePaths = [ dir ];
        NoNewPrivileges = true;
        # Every server in one slice, capped together (browser.limits).
        # Not ProcSubset=pid: the residential plugin reads /proc/net/tcp.
        Slice = "hermes-camofox.slice";
      }
      // cfg.backendBindRules user;
    };
in
{
  # Per agent (./options.nix says why not host-wide).
  options.services.hyperhermes.agents = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule (
        { config, ... }:
        {
          config.settings = lib.mkIf (cfg.browser.enable && config.browser.enable) {
            browser = {
              cloud_provider = lib.mkDefault "camofox";
              # A stable per-agent userId: Camofox keeps that profile's cookies.
              camofox.managed_persistence = lib.mkDefault true;
              # The turn-end cleanup forgets the task's tab id; the next turn of
              # the same session takes its still-open tab back (its own session
              # key only) instead of "No browser session" and a fresh tab that
              # lost the page's state (an open dialog, a filled form).
              camofox.adopt_existing_tab = lib.mkDefault true;
              # camofox plugin 1.2.x: true would send vault secrets over plain
              # HTTP to any host; managed off so an agent cannot set it.
              camofox.allow_insecure_transport = false;
              # Tab creation, which carries the first navigation, may take its
              # route budget (60 s with the challenge wait) before it answers.
              command_timeout = lib.mkDefault 65;
            };
            # User plugins load only when listed (a union, core's settingsFor).
            plugins = {
              enabled = [ "camofox" ];
              # The plugin is the store copy linked below; nothing re-pins it
              # from the live catalog unattended (hermes_cli/plugins_cadence.py,
              # off by default upstream; managed here so `hermes plugins
              # auto-update on` cannot turn it on).
              auto_apply = false;
            };
            # The gateway's browser-hosted Desktop (v0.23.0,
            # gateway/webapp_listener.py), off upstream; pinned off like the
            # other listeners an agent could open.
            webapp.enabled = false;
            agent.disabled_toolsets = lib.mkDefault [
              "browser-use"
              "browser-cdp"
            ];
          };
        }
      )
    );
  };

  # Per server (one per agent): parallel subagents each browse in their own
  # context, so these bound what N of them may hold at once.
  options.services.hyperhermes.browser.limits = {
    maxContexts = lib.mkOption {
      type = lib.types.ints.positive;
      default = 10;
      description = "Browser contexts (separate cookies and storage) one agent's server holds at once: its shared profile plus one per browsing subagent, cron run or residential task. Past it a new one is refused (503).";
    };
    maxTabsPerContext = lib.mkOption {
      type = lib.types.ints.positive;
      default = 4;
      description = "Tabs per context; past it a task recycles its own oldest tab first.";
    };
    maxTabs = lib.mkOption {
      type = lib.types.ints.positive;
      default = 24;
      description = "Tabs of all contexts of one server; keep it at least 2 per context, or a new context finds no tab to recycle (429).";
    };
    totalMemoryMaxMB = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = null;
      example = 24576;
      description = "MemoryMax of the slice holding every agent's browser server (hermes-camofox.slice), so many agents browsing at once cannot take the host's memory; null: no shared cap.";
    };
    memoryMaxMB = lib.mkOption {
      type = lib.types.ints.positive;
      default = 2560;
      description = "MemoryMax of one server (Firefox included), used only while the agent browses. At 80 % it restarts Firefox, which drops the pages of every context (every task) of that agent. All servers together are capped by the hermes-camofox slice (browser.limits.totalMemoryMaxMB).";
    };
  };

  options.services.hyperhermes.browser.extraServers = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule (
        { name, ... }:
        {
          options = {
            listen = lib.mkOption {
              type = lib.types.str;
              example = "10.0.0.1:9144";
              description = ''
                Address the client dials. Each connection is bridged, as
                the server's user, by core's owner-checking bridge to the
                server's loopback backend (127.0.0.1:<camofoxBackendBase +
                uid>, owner-only like an agent's). Who may dial it is the
                consumer's firewall.
              '';
            };
            keyFile = lib.mkOption {
              type = lib.types.str;
              readOnly = true;
              default = keyFile name;
              description = "The server's access key (0600 the user's); hermes-camofox-key-<name> makes it at boot. Hand it to the client as its CAMOFOX_API_KEY.";
            };
          };
        }
      )
    );
    default = { };
    description = ''
      Camofox servers of plain system users (users.users.<name>, static
      uid, the consumer's), each the browser of one client that is not an
      agent on this host (an agent in a container). The same server as an
      agent's, under the user's own uid, state in
      /var/lib/hermes/<name>/state/camofox; egress is the consumer's to
      confine.
    '';
  };

  config = lib.mkIf cfg.browser.enable {
    systemd.sockets = lib.mapAttrs' (
      user: s:
      lib.nameValuePair "hermes-camofox-extra-${user}" {
        description = "Camofox server of ${user} for its client";
        wantedBy = [ "sockets.target" ];
        listenStreams = [ s.listen ];
        socketConfig = {
          Accept = true;
          FreeBind = true;
          MaxConnections = 64;
        };
      }
    ) extra;

    services.hyperhermes.forwards.camofox = {
      label = "Camofox";
      portFor = hlib.camofoxPortFor;
      backendBase = hlib.camofoxBackendBase;
      enabledFor = user: cfg.agents.${user}.browser.enable;
    };

    # The dash nests it as hermes.slice/hermes-camofox.slice, outside system.slice.
    systemd.slices.hermes-camofox = {
      description = "Camofox browser servers of the hermes agents";
      sliceConfig = lib.optionalAttrs (lim.totalMemoryMaxMB != null) {
        MemoryMax = "${toString lim.totalMemoryMaxMB}M";
      };
    };

    systemd.services = lib.mkMerge [
    # An extra server's backend is owner-only like an agent's (core's
    # firewall gates those through the forwards).
      { hermes-firewall.script = lib.mkIf (extra != { }) (
      lib.mkAfter (
        lib.concatMapStrings (user: ''
          port=$((${toString hlib.camofoxBackendBase} + $(id -u ${user})))
          iptables -w -A ${hlib.chain} -p tcp --dport "$port" -m owner --uid-owner ${user} -j RETURN
          iptables -w -A ${hlib.chain} -p tcp --dport "$port" -m owner --uid-owner 0 -j RETURN
          iptables -w -A ${hlib.chain} -p tcp --dport "$port" -j REJECT --reject-with tcp-reset
        '') (lib.attrNames extra)
      )
    ); }
      (lib.mkMerge (
        lib.mapAttrsToList (user: _: {
          "hermes-camofox-${user}" = serverUnit user;
          # The key, before the server or its client needs it.
          "hermes-camofox-key-${user}" = {
            description = "Camofox access key of ${user}";
            wantedBy = [ "multi-user.target" ];
            unitConfig.RequiresMountsFor = [ (hlib.stateDir user) ];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              User = user;
              ExecStart = ensureKey user;
            }
            // cfg.backendBindRules user;
          };
          "hermes-camofox-extra-${user}@" = {
            description = "Camofox bridge for ${user}'s client";
            wants = [ "hermes-camofox-${user}.service" ];
            after = [ "hermes-camofox-${user}.service" ];
            serviceConfig = {
              User = user;
              ExecStart = "${cfg.tcpOwnerBridge}/bin/hermes-tcp-owner-bridge ${toString hlib.camofoxBackendBase}";
              StandardInput = "socket";
              StandardError = "journal";
            }
            // cfg.backendBindRules user;
            unitConfig.CollectMode = "inactive-or-failed";
          };
        }) extra
      ))
      (forEachUser (
      user:
      {
        "hermes-camofox-${user}" = serverUnit user;

        # Started by the first connection to the agent's root-held port.
        "hermes-camofox-fwd-${user}@" = {
          wants = [ "hermes-camofox-${user}.service" ];
          after = [ "hermes-camofox-${user}.service" ];
        };

        # The key rides the agent's .env (CAMOFOX_API_KEY is what the
        # plugin sends as its Bearer token); the managed .env is
        # world-readable. The plugin's link is renewed before every start,
        # after core's preStart created the directory.
        "hermes-agent-${user}".preStart = lib.mkAfter ''
          # In the home and in each named profile (a home of its own, which
          # core's merge gives the same plugins.enabled). A profile without
          # plugins/ gets one: skipped, it would start without the link and
          # hermes' left-core migration would install upstream's copy there.
          for home in ${hlib.stateDir user}/.hermes ${hlib.stateDir user}/.hermes/profiles/*/; do
            [ -d "$home" ] || continue
            plugins=''${home%/}/plugins
            mkdir -p "$plugins"
            # A real directory here is hermes' own catalog install (the
            # left-core migration of a profile that started without this
            # link); `ln -sfn` would put the link inside it and leave
            # upstream's copy, without downloads/captcha/native vision, in
            # charge. It is only plugin code, so it goes.
            if [ -d "$plugins/camofox" ] && [ ! -L "$plugins/camofox" ]; then rm -rf "$plugins/camofox"; fi
            ln -sfn ${plugin} "$plugins/camofox"
            meta=$plugins/.install-metadata.json
            { [ -s "$meta" ] && ${pkgs.jq}/bin/jq -e 'type == "object"' "$meta" >/dev/null 2>&1 && cat "$meta" || echo '{}'; } \
              | ${pkgs.jq}/bin/jq --slurpfile rec ${plugin.installRecord} '.camofox = $rec[0]' > "$meta.tmp"
            mv "$meta.tmp" "$meta"
          done
          ${ensureKey user}
          env_file=${hlib.stateDir user}/.hermes/.env
          ${pkgs.gnused}/bin/sed -i \
            '/^# BEGIN hermes-native camofox$/,/^# END hermes-native camofox$/d' "$env_file"
          {
            echo "# BEGIN hermes-native camofox"
            echo "CAMOFOX_URL=http://127.0.0.1:${toString (hlib.camofoxPortFor user)}"
            echo "CAMOFOX_API_KEY=$(${pkgs.coreutils}/bin/cat ${keyFile user})"
            echo "# END hermes-native camofox"
          } >> "$env_file"
        '';
        # The dashboard loads the same plugin link (the desktop and web
        # chats' browser tools run in it), but its own unit does not name
        # the plugin: without this a plugin-only change restarted the
        # gateway and left a running dashboard on the old tools (seen
        # 2026-12-04: browser_tabs missing in dave-hermes' chat after the
        # deploy that added it). A stopped on-demand dashboard stays
        # stopped; the next start loads the new link anyway.
        "hermes-dashboard-${user}".restartTriggers = [ plugin ];
      }
    ))
    ];

    systemd.tmpfiles.rules = lib.mapAttrsToList (
      user: _: "d ${hlib.camofoxDir user} 0700 ${user} ${groupOf user} - -"
    ) (browserAgents // extra);
  };
}
