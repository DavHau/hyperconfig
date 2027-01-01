# The agent registry `services.hyperhermes.agents` and the host-wide
# collection points every agent's config.yaml, .env and PATH carry.
# Feature modules extend the per-agent submodule by redeclaring `agents`
# with options of their own, and contribute through the collection points
# (settings, environment, extraPackages, skillDirs, forwards).
{ hermes-agent }:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.hyperhermes;
  hlib = import ../../lib/core.nix { inherit lib; };
  isLoopback = addr: lib.hasPrefix "127.0.0.1:" addr || lib.hasPrefix "[::1]:" addr;
  inStore = path: lib.hasPrefix builtins.storeDir (toString path);
  yaml = pkgs.formats.yaml { };

  # config.yaml's `model`: the host-wide initialModel and an agent's own.
  modelType = lib.types.submodule {
    options = {
      provider = lib.mkOption {
        type = lib.types.str;
        description = "Provider name of the model.";
      };
      base_url = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "OpenAI-compatible endpoint of the provider. Null omits the base_url key.";
      };
      default = lib.mkOption {
        type = lib.types.str;
        description = "Model id inside that provider.";
      };
      supersedes = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "claude-opus-5-5" ];
        description = ''
          Earlier seeds of this model (ids inside the same provider). The
          seed writes only once, so an agent seeded before keeps the old
          id; preStart moves a config.yaml (home and every profile) whose
          model is one of these on this provider to `default`, once per
          config and new default (./model-supersede.py). A model the user
          picked that is not listed is never touched, nor a switch back
          to the old id after the move.
        '';
      };
    };
  };

  # Keys that are both host-wide and per agent.
  sharedOptions = with lib; {
    settings = mkOption {
      inherit (yaml) type;
      default = { };
      description = "Hermes settings, managed (locked) keys of the agent's config.yaml.";
    };
    environment = mkOption {
      type = types.attrsOf types.str;
      default = { };
      description = ''
        Non-secret env vars, managed (locked) keys of the agent's .env.
        Features define their entries with lib.mkDefault; operator
        definitions win.
      '';
    };
    extraPackages = mkOption {
      type = types.listOf types.package;
      default = [ ];
      description = "Packages on the agent's PATH, in addition to the built-in toolset.";
    };
    skillDirs = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = lib.literalExpression ''[ "''${mySkill}/share/skills" ]'';
      description = ''
        Skill roots (directories of <name>/SKILL.md) the agent reads, as
        hermes' skills.external_dirs. A store path is listed there as
        root's read-only copy of it under
        /var/lib/hyperhermes-skills/<name>/ (hermes-skills-<name>), so
        editing a skill updates that copy without restarting the gateway.
        A skill's name must be unique across every root, hermes' bundled
        skills included, or skill_view refuses both copies as ambiguous.
      '';
    };
  };
in
{
  imports = [
    (lib.mkRenamedOptionModule [ "services" "hyperhermes" "memoryHigh" "gateway" ] [ "services" "hyperhermes" "memoryBudget" ])
    (lib.mkRemovedOptionModule [ "services" "hyperhermes" "memoryHigh" "dashboard" ]
      "No MemoryHigh on the dashboards any more (container-slots.nix header, Memory limits never stall the host).")
  ];
  options.services.hyperhermes =
    with lib;
    {
      package = mkOption {
        type = types.package;
        default = import ./package.nix {
          inherit lib hermes-agent;
          inherit (pkgs.stdenv.hostPlatform) system;
        };
        defaultText = literalMD "hermes-agent from this flake's input, with the wheel patches in modules/core/patches";
        description = "The hermes package every agent runs.";
      };

      pythonPackages = mkOption {
        type = types.functionTo (types.listOf types.package);
        default = import ../../lib/python-packages.nix;
        defaultText = literalExpression "hyperhermes.lib.pythonPackages";
        description = ''
          Python libraries in every agent's writable venv
          (<stateDir>/.venv), as a `python.withPackages` argument. The agent
          pip-installs anything else on top.
        '';
      };

      initialModel = mkOption {
        type = types.nullOr modelType;
        default = null;
        description = ''
          Seed-once model. preStart writes it into config.yaml only when no
          model is configured there, so the user's runtime /model switches
          persist. NEVER set settings.model (asserted): it is re-merged on
          every start and would clobber the choice.
        '';
      };

      compactionModel = mkOption {
        type = types.nullOr types.str;
        default = "claude-opus-5-6";
        description = ''
          Anthropic model that writes the context-compaction summaries
          (auxiliary.compression) of every agent with an Anthropic
          credential declared in Nix (ANTHROPIC_TOKEN, ANTHROPIC_API_KEY or
          CLAUDE_CODE_OAUTH_TOKEN in its environment or secretEnv, e.g.
          TeamClaude), in its home and
          in every profile, including profiles created later: the route
          rides the agent's managed config, which hermes overlays on each
          profile's. Being managed, the agent side (dashboard, CLI, a
          profile's config.yaml) cannot change it; set
          settings.auxiliary.compression (host or agent) instead, which
          replaces this default as a whole. When that model fails (rate
          limit, overload, outage, auth), hermes retries the summary on the
          session's own main model (through the gateway:
          patches/hermes-aux-anthropic-env-gateway.patch). Agents without
          such a credential (also ones with only a runtime `hermes auth`
          login) keep hermes' `auto` route, the session's own main model.
          Null: no default.

          Why a route at all: without one, hermes' `auto` route for an
          anthropic main model refused a gateway base_url (TeamClaude) as
          "not an Anthropic-compatible host", so every compaction fell
          back to an almost empty deterministic summary ("no auxiliary LLM
          provider configured"); the patch above fixes that refusal, the
          route makes the summarizer Opus rather than the main model.
        '';
      };

      perUserTmp = mkOption {
        type = types.bool;
        default = false;
        description = ''
          The host gives every user a private /tmp and /var/tmp instance at
          /tmp/.inst/<user> and /var/tmp/.inst/<user> (as pam_namespace
          does). The agent units then bind the owner's instances, so the
          agent sees the /tmp of the owner's own sessions. A missing
          instance stops the unit instead of quietly putting it on the
          shared /tmp.
        '';
      };

      hardening = {
        enable = mkOption {
          type = types.bool;
          default = false;
          description = ''
            Shrink the kernel attack surface of every agent's gateway and
            dashboard units (hermes-agent-<name>, hermes-dashboard-<name>)
            with hardening.serviceConfig, against local privilege escalation
            by a prompt-injected agent. The agent's tools (terminal, code
            execution) are children of these units and inherit it. The
            agent account's user manager (user@<uid>) gets the same set, as
            the units hand their tools its session bus: whatever a tool
            starts there (`systemd-run --user`, a D-Bus activated service)
            is hardened too.

            Cost, inside agent tools and the account's user units: no user
            or other namespaces, so rootless podman/docker, bwrap and
            unshare fail; no privilege gain on exec, so sudo, su and every
            other setuid or file-cap wrapper fails; no ptrace (strace, gdb),
            mount, clock, kernel module or other syscalls outside systemd's
            @system-service, and no io_uring (they fail with EPERM). Not
            affected: the agent's slot (root nspawn, started over the slot
            control socket) and nix builds (the nix-daemon builds), nor the
            owner's own ssh login shells (though user units they start are).
          '';
        };

        serviceConfig = mkOption {
          type = types.attrsOf types.anything;
          readOnly = true;
          internal = true;
          default = import ./hardening.nix;
          defaultText = literalExpression "import modules/core/hardening.nix";
          description = ''
            The unit settings hardening.enable adds to the agent units
            (./hardening.nix, plain data so a check without core can run a
            transient unit with exactly this set).
          '';
        };
      };

      oom = {
        gatewayScoreAdjust = mkOption {
          type = types.ints.between (-1000) 1000;
          default = -100;
          description = ''
            OOMScoreAdjust= of every agent's gateway and dashboard unit: the
            kernel OOM killer takes them after anything at 0 or above that
            is not 10 % of RAM+swap larger (the units are uncapped, so a
            leaking gateway must still be killable). Their unit also gets
            ManagedOOMPreference=avoid.
          '';
        };
        toolScoreAdjust = mkOption {
          type = types.ints.between (-1000) 1000;
          default = 300;
          description = ''
            oom_score_adj every shell the agent's terminal tool starts
            raises itself to (foreground and background commands and what
            they spawn: builds, browsers, servers): the tools share the
            gateway's cgroup and would inherit its low value, so `bash` on
            the units' PATH and $SHELL is a wrapper that raises it before
            running the real bash. Raising needs no privilege; a tool can't
            go below the gateway's value. execute_code's python runs in
            its own systemd scope at +300 at least
            (patches/hermes-code-kernel-scope.patch). Not covered, keeping
            the gateway's value: MCP servers, which hermes starts directly.
          '';
        };
      };

      dashboardIdleExit = mkOption {
        type = types.nullOr types.ints.positive;
        default = null;
        example = 1800;
        description = ''
          Seconds of no use after which every agent's dashboard
          (hermes-dashboard-<name>: the web dashboard and the chat backend
          of the desktop apps) exits; null keeps it running from boot, as
          before (agents.<name>.dashboardIdleExit overrides it). With a
          value the dashboard is on demand: it does not start at boot, the
          first connection to its root-held port (./forwards.nix) or a
          hermes-notify message starts it, and boot starts it only for work
          its last run left (an interrupted turn, a subagent or background
          job result not yet delivered). "No use" means no open WebSocket,
          no HTTP request in flight, no running or queued turn, subagent,
          cron job, background process, prompt waiting on a human or
          undelivered notice (patches/hermes-dashboard-idle-exit.patch);
          the exit goes through hermes' retirement fence, which closes
          admission first. A cold start (5-12 s on som, measured from
          the unit's start to the notify socket during a fleet-wide
          restart) sits on the first request: the bridge waits up to
          120 s, nginx's shortest proxy timeout in front of a dashboard
          is 30 s (vault-request), so a first request waits but does not
          fail. An idle keep-alive client does not hold it up: the
          bridge ends once the backend closed (tcp-owner-bridge.rs).
        '';
      };

      shutdownStopBudget = mkOption {
        type = types.nullOr types.ints.positive;
        default = 20;
        description = ''
          Seconds a gateway or dashboard stop may take while the whole
          system (or the container it runs in) shuts down; null drains as
          on any stop. A deploy restart of the unit drains running turns
          for up to agent.restart_drain_timeout (90 s) because the process
          comes straight back; a shutdown only waits for it (a deploy that
          restarts a whole container is a shutdown of that guest, so hermes
          inside gets this budget then too), with the model
          provider's route often already going down (som 2026-12-16: one
          cron turn held a reboot for 141 s and was lost anyway). The
          units' root ExecStop writes the budget to
          /run/hermes-system-stopping only while `systemctl
          is-system-running` says stopping, and the gateway caps its
          drain, cron floor and watchdog to it
          (patches/hermes-system-shutdown-bounded-stop.patch). A chat turn
          it cuts short continues after the boot (resume-pending,
          restart_auto_continue); restart-safe cron workers and background
          jobs are re-adopted; an agent cron run still in flight fails
          (its owner is told) instead of holding the reboot, as one that
          outlived the 90 s drain did before. Keep it below the
          stop timeout of a container that runs hermes inside
          (container@*.service, 30 s by default on this fleet).
        '';
      };

      memoryBudget = mkOption {
        type = types.nullOr types.ints.positive;
        default = 768;
        description = ''
          Transcript-shedding budget in MiB of every agent's gateway
          (agents.<name>.memoryBudget overrides it), null for hermes' own
          "auto": the agent's agent.agent_cache.memory_high_mb is set to
          65 % of it, and past it the gateway drops idle sessions' cached
          transcripts (reloaded from disk, prompt cache re-paid on their
          next turn). It is compared with the whole unit's anonymous memory,
          tool processes included. No MemoryHigh= on the units: a cgroup at
          its MemoryHigh reclaims and swaps its own pages in a loop even
          with the host's RAM free, which stalls turns and burns kernel CPU
          (container-slots.nix header, Memory limits never stall the host).
        '';
      };

      memoryLow = mkOption {
        type = types.nullOr types.ints.positive;
        default = null;
        example = 256;
        description = ''
          MemoryLow= in MiB of every agent's gateway unit: memory the kernel
          reclaims from it only after unprotected cgroups, so a host under
          pressure swaps batch work before the gateways' working set. Holds
          only as far as every ancestor slice (system.slice) reserves too.
        '';
      };

      homeEnvironment = mkOption {
        type = types.attrsOf types.str;
        default = { };
        example = {
          npm_config_cache = "$HOME/.cache/npm";
        };
        description = ''
          Non-secret env vars whose values name paths under `$HOME`, for
          defaults the host sets in its login sessions (environment.variables
          or sessionVariables expand `$HOME` per user). The units have no
          login session and nothing expands them, so each agent gets the
          literal `$HOME` replaced by its account home. They join the
          environment entries (managed keys of the agent's .env); an
          agent's own environment wins.
        '';
      };

      sshKeyHosts = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [ "gpu.example" ];
        description = ''
          ssh_config host patterns an agent reaches with its own key
          (agents.<name>.sshKeyFile), and only that key.
        '';
      };

      forwards = mkOption {
        internal = true;
        default = { };
        description = ''
          Root-held loopback ports per agent, each bridged per connection to
          a backend the owner binds at backendBase + uid, and owner-only in
          the firewall. Core declares the dashboard's; features add theirs.
        '';
        type = types.attrsOf (
          types.submodule {
            options = {
              label = mkOption {
                type = types.str;
                description = "Name in the unit descriptions.";
              };
              portFor = mkOption {
                type = types.functionTo types.port;
                description = "Agent name -> its root-held port.";
              };
              backendBase = mkOption {
                type = types.port;
                description = "The owner's backend listens on backendBase + uid.";
              };
              startUnitFor = mkOption {
                type = types.functionTo (types.nullOr types.str);
                default = _: null;
                defaultText = literalExpression "_: null";
                description = ''
                  Agent name -> a unit every connection starts before the
                  bridge dials (Upholds= and After= of the per-connection
                  bridge: started again should it stop while a connection
                  lasts), or null. The bridge then waits up to 120 s for
                  the backend to listen. For a backend that runs on demand.
                '';
              };
              waitSecs = mkOption {
                type = types.ints.between 0 600;
                default = 0;
                description = ''
                  Seconds the bridge waits for a backend that is not
                  listening, where startUnitFor names no unit: for one that
                  runs all the time and is down only while it restarts.
                '';
              };
              enabledFor = mkOption {
                type = types.functionTo types.bool;
                default = _: true;
                defaultText = literalExpression "_: true";
                description = ''
                  Agent name -> whether that agent gets this forward (its
                  socket, bridge and owner gates). A feature an agent opted
                  out of passes its per-agent switch here.
                '';
              };
            };
          }
        );
      };

      tcpOwnerBridge = mkOption {
        type = types.package;
        readOnly = true;
        default = import ../../pkgs/tcp-owner-bridge { inherit pkgs; };
        defaultText = literalExpression "hyperhermes.packages.<system>.tcp-owner-bridge";
        description = "The owner-checking per-connection bridge, for features that publish more owner-bound ports.";
      };

      agents = mkOption {
        default = { };
        description = ''
          Hermes agents on this host, by account name. Each runs natively as
          a login account of its own: it reaches the whole home directory,
          the session bus and every host tool of that account.
        '';
        type = types.attrsOf (
          types.submodule {
            options = sharedOptions // {
              uid = mkOption {
                type = types.int;
                description = ''
                  The agent account's uid. Backend ports derive from it, and
                  a host the agents ssh into gives the agent the same uid.
                '';
              };
              description = mkOption {
                type = types.nullOr types.str;
                default = null;
                description = "Account description; null leaves it to another module.";
              };
              localEndpoints = mkOption {
                type = types.attrsOf (
                  types.submodule {
                    options = {
                      port = mkOption {
                        type = types.port;
                        description = "TCP port on this host's own addresses (loopback).";
                      };
                      owner = mkOption {
                        type = types.nullOr types.str;
                        default = null;
                        description = ''
                          Account whose listener answers there (static uid);
                          null: any (privileged ports, daemons without a
                          static uid).
                        '';
                      };
                    };
                  }
                );
                default = { };
                description = ''
                  This host's loopback TCP services the agent is handed (by
                  URL, config or CLI), by name: the dashboard's and each
                  feature's. Read-only to hermes; a host that confines the
                  agent's local connections to an allowlist (hyperconfig's
                  zt-eu-lan-guard `noLan.localPortsFor`) takes it from
                  here. The agent's own listeners need no entry.
                '';
              };
              initialModel = mkOption {
                type = types.nullOr modelType;
                default = null;
                description = ''
                  This agent's seed-once model, in place of the host-wide
                  services.hyperhermes.initialModel (same semantics: written
                  only when config.yaml has no model yet). Null: the
                  host-wide one.
                '';
              };
              sshKeys = mkOption {
                type = types.listOf types.str;
                default = [ ];
                description = "SSH keys that log in as the agent account (hermes CLI, hermes-desktop).";
              };
              secretEnv = mkOption {
                type = types.attrsOf types.str;
                default = { };
                description = ''
                  Env var name -> host file path (raw secret value, no KEY=
                  prefix), read at runtime. Each entry rides a systemd
                  credential into hermes-agent-<name> and is rewritten into
                  the owner's $HERMES_HOME/.env before the agent starts, and
                  into each named profile's .env (at that start and when a
                  profile appears, hermes-profile-env-<name>.path). It never
                  enters the store; restart hermes-agent-<name> after a
                  rotation. With lockedConfig the credentials go to
                  hermes-locked-<name> instead, which writes them into root's
                  .env: restart hermes-locked-<name> after a rotation (that
                  restarts the gateway and the dashboard too). "Host" is
                  the machine running the agent: where that is a container
                  whose paths are themselves copies made at its start (e.g.
                  nspawn credentials), a rotation on the outer host needs
                  the container restarted instead.
                '';
              };
              dashboardDropEnv = mkOption {
                type = types.listOf types.str;
                default = [ ];
                example = [ "HERMES_DESKTOP" ];
                description = ''
                  Keys removed from the owner's $HERMES_HOME/.env before
                  every start of hermes-dashboard-<name>, as Python regular
                  expressions matched against the whole key. The agent can
                  write its .env, so a key that must never reach the dashboard
                  goes here; HERMES_MANAGED and HERMES_MANAGED_DIR always go.
                  With lockedConfig nothing is removed (the dashboard reads
                  the pinned .env the agent cannot write); instead evaluation
                  fails if environment or secretEnv sets a key these patterns
                  (as POSIX extended regular expressions, builtins.match) or
                  HERMES_MANAGED(_DIR) name.
                '';
              };
              lockedConfig = mkOption {
                type = types.bool;
                default = false;
                description = ''
                  Whether everything hermes reads as its configuration is
                  root's, immutable and Nix-generated: config.yaml (with
                  initialModel as its model), .env (the Nix environment plus
                  secretEnv), .op.env, active_profile, gateway.json and the
                  plugins, hooks, profiles, lib and patches directories.
                  Nothing running as the agent's uid (gateway, dashboard,
                  their tools, the account's own `hermes` sessions) can
                  change them; see core's locked-config.nix. $HERMES_HOME is
                  /var/lib/hermes/<name>/home then, not the state
                  directory's .hermes. Runtime configuration from the
                  dashboard or the CLI (`/model`, the settings and keys
                  pages, `hermes config set`, plugin installs, profiles)
                  fails or does not persist: change the Nix options instead.
                  Needs a state filesystem with the immutable flag. Not with
                  the browser feature, which writes the agent's .env and
                  plugins at runtime.
                '';
              };
              profileSkills = mkOption {
                type = types.attrsOf (
                  types.attrsOf (
                    types.submodule {
                      options = {
                        source = mkOption {
                          type = types.path;
                          description = "The skill's directory (SKILL.md and any references/, scripts/).";
                        };
                        managed = mkOption {
                          type = types.bool;
                          default = false;
                          description = ''
                            false: seeded once, when profiles/<profile>/skills/<skill>
                            does not exist; from then on the agent (and its background
                            skill review) owns it like any skill it wrote. true: its
                            files are rewritten from `source` whenever the profiles are
                            synced (every gateway start and profile change); files the
                            agent adds beside them stay.
                          '';
                        };
                      };
                    }
                  )
                );
                default = { };
                example = lib.literalExpression ''{ work.tools = { source = "''${myTools}/share/skills/tools"; managed = true; }; }'';
                description = ''
                  Skills of named profiles, by profile and skill name, for skills
                  that must reach one profile only (a skillDir reaches every
                  profile). Installed by the profile sync (./profile-env.py) into
                  each existing profile of that name; a profile is not created.
                '';
              };
              sshKeyFile = mkOption {
                type = types.nullOr types.str;
                default = null;
                description = ''
                  Runtime path of the agent's own ssh private key, readable by
                  the agent only. Used for the hosts in
                  services.hyperhermes.sshKeyHosts.
                '';
              };
              dashboardIdleExit = mkOption {
                type = types.nullOr types.ints.positive;
                default = cfg.dashboardIdleExit;
                defaultText = literalExpression "config.services.hyperhermes.dashboardIdleExit";
                description = "This agent's services.hyperhermes.dashboardIdleExit: seconds, or null for an always-on dashboard.";
              };
              memoryBudget = mkOption {
                type = types.nullOr types.ints.positive;
                default = cfg.memoryBudget;
                defaultText = literalExpression "config.services.hyperhermes.memoryBudget";
                description = "This agent's transcript-shedding budget in MiB (services.hyperhermes.memoryBudget).";
              };
              residentMemory = mkOption {
                type = types.nullOr types.ints.positive;
                default = null;
                example = 768;
                description = ''
                  Never swap this agent's gateway unit out (MemorySwapMax=0),
                  and keep up to this many MiB of it, its file cache
                  included, from being reclaimed (MemoryMin=): for an agent
                  someone waits for, such as a voice assistant. An idle
                  gateway is otherwise swapped out by any busy neighbour, and
                  its next turn first reads itself back from a busy disk
                  (measured: 6-12 s instead of 1.6 s). Set it above the unit's
                  peak, what it had in swap included. The MemoryMin= holds
                  only as far as every ancestor slice (system.slice) has one
                  covering it. Null: only memoryLow.
                '';
              };
            };
          }
        );
      };
    }
    // sharedOptions;

  config = lib.mkIf (cfg.agents != { }) {
    services.hyperhermes = {
      settings = {
        # hermes copies its bundled skills into ~/.hermes/skills on every
        # start; productivity/maps declares `name: maps`, and host skill
        # roots ship their own maps skill for the same job. Two skills of
        # one name make skill_view refuse both ("Ambiguous skill name",
        # tools/skills_tool.py), so the bundled copy is disabled. The list
        # CONCATENATES with an operator's entries; re-enabling needs
        # lib.mkForce.
        skills.disabled = [ "maps" ];

        # A message sent while the agent works is injected after the
        # current step (steer) instead of cutting the turn (upstream's
        # interrupt), which left deploys and result handling half done.
        # /queue and /busy still pick another behaviour per message.
        display.busy_input_mode = lib.mkDefault "steer";

        # No approval gate. Cron runs and subagents have nobody to answer
        # it: a flagged command ended BLOCKED or parked as pending_approval.
        # Every command gate (tools/approval.py: check_all_command_guards,
        # check_execute_code_guard, _run_approval_gate) returns approved for
        # `off` before any prompt, LLM check or queue; the hardline floor
        # (rm -rf /, mkfs, reboot, ...) still refuses.
        approvals.mode = lib.mkDefault "off";

        # Memory looks after itself: when MEMORY.md/USER.md is full, the
        # background review's consolidation (patch/remove) applies at once
        # instead of waiting for /memory approve, to exactly the entries it
        # matched, after a snapshot in memories/.history/ (last 30 days plus
        # the newest 50 kept; consolidations.jsonl logs each one). One that
        # removes more than half the entries or 40% of the characters is
        # still staged for /memory approve. Writes staged before are settled
        # at the next start (./replay-memory-pending.py); a record dropped
        # there is kept whole in memories/.history/dropped/<id>.json.
        # Restore: a consolidations.jsonl line's "backup" is the file before
        # that consolidation; as root, $H = the agent's HERMES_HOME:
        #   install -m600 -o <agent> -g users $H/memories/.history/<ts>-MEMORY.md \
        #     $H/memories/MEMORY.md.new && mv $H/memories/MEMORY.md.new $H/memories/MEMORY.md
        # Running sessions keep their prompt until their next session.
        # patches/hermes-memory-background-consolidation.patch; "stage" is
        # upstream's behaviour.
        memory.background_consolidation = lib.mkDefault "auto";

        # Speech-to-text auto-detects the language. hermes defaults
        # stt.language to "en" (hermes_cli/config_defaults.py), which every
        # provider without its own stt.<provider>.language gets, so the
        # dashboard's voice button transcribed German as English. "" is
        # hermes' auto-detect value: _resolve_stt_language
        # (speech/transcription/transcriber.py) skips empty strings and returns
        # None, and faster-whisper (the `local` provider) then detects the
        # language itself. Managed, so a dashboard pick of a fixed
        # language does not persist; set stt.language (or
        # stt.<provider>.language) in Nix to pin one.
        stt.language = lib.mkDefault "";

        # process_manage stays a direct tool instead of hiding behind the
        # tool-search bridge (tool_search/tool_describe/tool_call). Agents
        # poll and wait on background jobs all the time: ~4800 of ~8600
        # bridge calls on som in two weeks were process_manage, each one a
        # wrapped call and a chance to pick a wrong name. An explicit list
        # REPLACES hermes' curated default (tools/tool_search.py,
        # hermes_cli/config_defaults.py tools.tool_search.defer), so this
        # is that default of hermes v1.1.2 minus process_manage and
        # text_to_speech (direct here since before upstream deferred it):
        # recheck it on a hermes bump (a tool hermes adds to its default list
        # stays direct here until added). Plugin and MCP tools (browser_*)
        # defer regardless of this list.
        tools.tool_search.defer = lib.mkDefault [
          "computer_use"
          "session_search"
          "image_generate"
          "todo_list"
          "cronjob_manage"
          "browser_vault"
          "drive_preview"
          "gui_tour"
          "desktop_preview"
          "annotate_preview"
          "manage_catalog"
          "show_tip"
          "desktop_project"
          "close_terminal"
          "set_theme"
          "read_terminal"
          "read_window_below"
          "focus_pane"
        ];

        # A dashboard restart (every deploy that changes the agent's
        # environment) continues the chat turns it interrupted, without
        # waiting for a client to reopen them, and drains first
        # (patches/hermes-dashboard-resume-after-restart.patch).
        # on_startup reopens sessions with an unfinished turn or an
        # undelivered subagent result server-side; freshness_minutes (15
        # upstream) bounds how old an interrupted turn may be, a day
        # covers a session nobody looks at overnight. max_attempts
        # (upstream 2) counts crashes and restarts that interrupt the turn
        # soon after it was continued: it stops a turn that crashes the
        # backend, and it is the loop breaker for the infra agent's own
        # self-deploy (its turn deploys som, the switch restarts it, the
        # turn is auto-continued, and must not deploy again forever). A
        # turn that worked 10 min before a planned restart gets its
        # attempts back (patches/hermes-stuck-guard-planned-restarts.patch).
        # shutdown_drain_seconds lets a running tool call finish before the
        # turn is interrupted; ./agents.nix keeps the dashboard unit's stop
        # timeout above it.
        desktop.auto_continue = {
          on_startup = lib.mkDefault true;
          freshness_minutes = lib.mkDefault 1440;
        };
        dashboard.shutdown_drain_seconds = lib.mkDefault 60;
        # The gateway's side of the same (gateway-run chats: messaging,
        # the API server, `hermes chat`). A stop (each deploy that
        # restarts the unit) lets running turns finish for up to
        # restart_drain_timeout seconds (upstream 0: interrupt at once);
        # ./agents.nix keeps the unit's TimeoutStopSec above it. A turn
        # still running then, or one a crash cut short, continues once by
        # itself after the restart with the recovery note (check state
        # before retrying a step whose result is not recorded)
        # (patches/hermes-restart-durability-v1.patch,
        # restart_auto_continue; upstream: "send your message again", and
        # after a crash the session waits for /discard).
        # A one-shot run (`hermes chat -q/-Q`, headless agents started as
        # units) whose gateway restarts mid-turn waits up to 10 min per
        # restart for it, re-attaches and follows its turn: one the drain
        # let finish is read, one the restart cut short is continued once
        # with the same recovery note (at most 3 times per run); a run that
        # cannot continue exits 75 naming its session. A submit refused for
        # a held state.db writer is retried (upstream: the client gives up
        # at once; patches/hermes-oneshot-restart-durable.patch).
        agent = {
          restart_drain_timeout = lib.mkDefault 90;
          restart_auto_continue = lib.mkDefault true;
          oneshot_restart_wait_seconds = lib.mkDefault 600;
        };
        # hermes 1.0 relays dashboard/`hermes serve` chats into the profile's
        # gateway unless dashboard.sessions is `legacy` (upstream #163897;
        # hermes_cli/web_server_session_relay.py). Our dashboards keep running
        # the chats in-process: the on-demand dashboard unit, its drain and
        # auto-continue above, the idle exit and the SSO front all assume it,
        # and on a NixOS-managed home the relay would only attach to the
        # agent's gateway unit (attach_only_reason "managed_install").
        # Moving to gateway-run chats is a separate step after the switch.
        dashboard.sessions = lib.mkDefault "legacy";
        # Background subagents (delegate_task) a restart, crash or usage limit
        # stops continue in their OWN conversation and worktree: hermes 1.0's
        # delegation.auto_resume (agent/subagents/auto_resume.py, upstream
        # #154163 #154353 #164016). Upstream's default is off (it spends
        # tokens unattended); Dave wants it on everywhere. Upstream runs the
        # scheduler in the gateway only; the chats of our legacy dashboards
        # (dashboard.sessions above) get their own
        # (patches/hermes-subagents-resume-after-restart.patch). Upstream
        # gives a child up after two automatic attempts or 6 h from its
        # first stop, so a long child died at its third deploy;
        # patches/hermes-restart-durability-v1.patch gives a run that made
        # progress its attempt back (up to 20 refunds) and restarts the
        # deadline from that progress, and tells the resumed child what the
        # restart did to its background processes and its own subagents.
        # And a resumed child continues its own interrupted turn from its
        # transcript: the model call the restart cut off is made again, a
        # tool call without a result gets the handed-over process (below)
        # or an UNKNOWN-effect result, no "you were stopped, end BLOCKED if
        # unsure" turn (patches/hermes-restart-durability-v2.patch).
        delegation = {
          auto_resume = lib.mkDefault true;
          auto_resume_deadline_minutes = lib.mkDefault 1440;
          resume_in_place = lib.mkDefault true;
        };
        # Background processes (terminal background=true) outlive a
        # graceful gateway or dashboard stop: each non-PTY one runs in its
        # own hermes-worker-<id>.scope (upstream, under the agent's
        # lingering user manager), writes to a log, and the next start
        # re-adopts it and delivers its output and exit status; one a
        # restart did kill is reported. Upstream v1 killed them all at
        # every stop (patches/hermes-restart-durability-v1.patch).
        # The same option hands a FOREGROUND command running at the stop
        # over to the next process (its own scope, output teed to a log),
        # instead of killing it (patches/hermes-restart-durability-v2.patch).
        terminal.background_restart_safe = lib.mkDefault true;

        # The OpenRouter model picker (desktop app, dashboard, TUI, /model)
        # lists every OpenRouter model that supports tool calling, after
        # hermes' curated picks, not only the curated manifest
        # (patches/hermes-openrouter-all-models.patch).
        model_catalog.openrouter_all_models = lib.mkDefault true;
        # OpenRouter never serves a Claude model to an agent that has a
        # working anthropic provider (TeamClaude): those rows leave every
        # model picker, and an OpenRouter request for one (delegate_task,
        # delegation.provider, cron, auxiliary, fallback, /model) runs on
        # anthropic with the same model instead, logged as a warning.
        # "Working" means a key is present: an API key or the OAuth /
        # TeamClaude pair ANTHROPIC_TOKEN + ANTHROPIC_BASE_URL; it is not
        # a health check. A rate-limited or failing anthropic provider
        # does NOT fall back to OpenRouter's Claude; an agent stays alive
        # through a non-Claude fallback model. Model-less OpenRouter uses
        # (image/video generation, the credits display) keep OpenRouter.
        # Whether the key is there is cached for 60 s: after it is removed,
        # OpenRouter Claude requests still go to anthropic and fail with an
        # auth error (no OpenRouter fallback) for up to 60 s; after it is
        # added, they stay on OpenRouter for up to 60 s more.
        # Agents without an Anthropic credential keep OpenRouter's Claude
        # (patches/hermes-openrouter-exclude-native.patch).
        model_catalog.openrouter_exclude_native = lib.mkDefault [ "anthropic" ];

        # Shared metrics off, and the offer answered "No thanks", so no
        # surface asks (the dashboard banner, Desktop's "Share usage
        # stats?" strip, the TUI). Every surface reads consent_state
        # (hermes_cli/observability/shared_metrics_consent.py) from the raw
        # config.yaml: answered once enabled or send is written, but an
        # "off" without offer_version == OFFER_VERSION (2 in v0.23.0 to v1.1.2) is
        # asked again; recheck it on a hermes bump. enabled is also the
        # only collection gate (relay_shared_metrics.py, enabled).
        # hermes 1.0 installs the catalog's `default: true` plugins into
        # every home on its own (hermes_cli/default_plugins.py: today the
        # Hermes Mobile connector, which adds dashboard routes, background
        # threads and a push relay) and the plugins of platforms that left
        # core (left_core_migration). Agents here get exactly the plugins
        # their Nix config links in: no fetch at runtime (the same switch
        # also stops pm's other on-demand PyPI installs; Nix provides the
        # Python env).
        security.allow_lazy_installs = lib.mkDefault false;
        # hermes v1.0.4+ applies catalog plugin updates unattended unless
        # plugins.auto_apply is false (unset meant off up to v1.0.2,
        # hermes_cli/plugins_cadence.py auto_apply_enabled). Every plugin
        # here is a store copy its Nix module pins (camofox, zulip,
        # vault-request, ...): a hermes bump re-pins them, never the agent.
        plugins.auto_apply = lib.mkDefault false;
        # v1.0.8 raised goals.max_turns (a /goal's continuation turns) from
        # 20 to 250: kept at 20, a runaway goal costs 12x less.
        goals.max_turns = lib.mkDefault 20;
        # v1.0.8's prompt suggestions (display.prompt_suggestions, on by
        # default): one extra request on the session's model after every
        # turn, for composer ghost text; off.
        display.prompt_suggestions = lib.mkDefault false;
        # v1.1.0's cron.proactive (on by default) has the model propose
        # scheduled jobs nobody asked for; off, jobs come only on request.
        # The "Schedule this job?" card that release adds is separate and
        # has no switch: approvals.mode = off does not skip it (it does not
        # appear where nobody can answer: cron, -q, the API server).
        # Also since v1.1.0: a job created without named toolsets that only
        # messages the user gets read-only toolsets (tools/cronjob_consent.py);
        # one that needs the terminal has to name it.
        cron.proactive = lib.mkDefault false;
        # v1.1.2's "Following through" prompt block (it replaced the two
        # enforcement blocks) also goes to Claude in chats with a person: a
        # question about something broken "is a request to fix it", and with
        # approvals.mode = off nothing asks first. Upstream's default models
        # (agent/model_guidance/follow_through.py) without claude, which
        # had neither older block; recheck the list on a hermes bump.
        # "auto" turns it on for Claude too.
        agent.tool_use_enforcement = lib.mkDefault [
          "gpt"
          "codex"
          "gemini"
          "gemma"
          "grok"
          "glm"
          "qwen"
          "deepseek"
          "muse"
          "kimi"
          "minimax"
          "mimo"
          "mistral"
        ];

        telemetry.shared_metrics = {
          enabled = lib.mkDefault false;
          send = lib.mkDefault false;
          offer_version = lib.mkDefault 2;
        };
      };

      # No sudo password card in the desktop app, dashboard or TUI: no
      # agent here can use sudo, so the prompt is a dead end. sudo then
      # fails at once with "a password is required", without a password
      # attempt (patches/hermes-no-sudo-prompt.patch). Not
      # SUDO_PASSWORD="": any SUDO_PASSWORD also lifts hermes' guard
      # against the model piping guessed passwords into sudo.
      environment.HERMES_SUDO_PROMPT = lib.mkDefault "0";

      forwards.dashboard = {
        label = "Dashboard";
        portFor = hlib.dashboardPortFor;
        backendBase = hlib.dashboardBackendBase;
        # An always-on one is down while it restarts. Refused at once, the
        # apps dial several times a second until it is back (som: some 200
        # refusals a minute); held, a dial is served as soon as it listens.
        # Below nginx's shortest proxy timeout in front of a dashboard (the
        # default 60 s, vault-request's session check).
        waitSecs = 25;
        # An on-demand dashboard (dashboardIdleExit) starts on a connection.
        startUnitFor =
          user: if cfg.agents.${user}.dashboardIdleExit != null then "hermes-dashboard-${user}.service" else null;
      };
    };

    assertions = [
      {
        assertion = lib.allUnique (lib.mapAttrsToList (_: a: a.uid) cfg.agents);
        message = "services.hyperhermes.agents: two agents share a uid.";
      }
    ]
    ++ lib.concatLists (
      lib.mapAttrsToList (
        user: a:
        [
          {
            assertion = !(cfg.settings ? model) && !(a.settings ? model);
            message = "services.hyperhermes.agents.${user}: settings.model is re-merged into config.yaml on EVERY start and would clobber the user's runtime model choice. Use services.hyperhermes.initialModel (seed-once) instead.";
          }
          {
            assertion =
              !lib.any inStore (lib.attrValues a.secretEnv ++ lib.optional (a.sshKeyFile != null) a.sshKeyFile);
            message = "services.hyperhermes.agents.${user}: secretEnv and sshKeyFile must be runtime paths outside the Nix store; the store is world-readable.";
          }
        ]
        ++ lib.concatLists (
          lib.mapAttrsToList (name: fwd: [
            {
              assertion =
                lib.count (u: fwd.portFor u == fwd.portFor user) (
                  lib.filter fwd.enabledFor (lib.attrNames cfg.agents)
                ) == 1;
              message = "services.hyperhermes: the ${name} port of ${user} (${toString (fwd.portFor user)}) collides with another agent's in its 1000-port window; give the new name an entry in portHashSalt in lib/core.nix.";
            }
            {
              # The forward lands on the backend's loopback bind. A
              # non-loopback listener would publish the agent's dashboard
              # or browser to the network.
              assertion = lib.all isLoopback config.systemd.sockets."hermes-${name}-fwd-${user}".listenStreams;
              message = "services.hyperhermes: socket hermes-${name}-fwd-${user} must listen on 127.0.0.1 only.";
            }
            {
              # The bridge would accept a self-connect inside the
              # ephemeral range (lib/core.nix: ephemeralPortLow).
              assertion = fwd.backendBase + a.uid < hlib.ephemeralPortLow config.boot.kernel.sysctl;
              message = "services.hyperhermes: the ${name} backend of ${user} (${toString fwd.backendBase} + uid) must stay below the ephemeral port range (${toString (hlib.ephemeralPortLow config.boot.kernel.sysctl)}+); pick a lower uid or move the window in lib/core.nix.";
            }
          ]) (lib.filterAttrs (_: fwd: fwd.enabledFor user) cfg.forwards)
        )
      ) cfg.agents
    );
  };
}
