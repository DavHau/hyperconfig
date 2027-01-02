# What an agent runs with: config.yaml settings, PATH and the preStart
# scripts that seed the model and the credentials. ./agents.nix applies
# it to the units and to the `hermes` shim, so an interactive session sees
# what the gateway sees.
{
  lib,
  pkgs,
  hlib,
  cfg,
  systemd ? pkgs.systemd,
}:
rec {
  hermesPackage = cfg.package;

  # cfg.settings arrives fully merged, the agent's own settings go over
  # it. Two leaves are special, unions rather than operator-wins:
  # skills.external_dirs (every skill root: host-wide and the agent's own
  # skillDirs, then any list an operator set directly) and plugins.enabled
  # (host-wide and per-agent features both list their plugins).
  # `lib.recursiveUpdate` replaces lists, so one list would otherwise drop
  # the others.
  #
  # Under both: the compaction summary route (options.nix,
  # compactionModel) for an agent that holds an Anthropic credential;
  # host or agent settings override it.
  hasAnthropicCredential =
    acfg:
    lib.any (k: lib.elem k [ "ANTHROPIC_TOKEN" "ANTHROPIC_API_KEY" "CLAUDE_CODE_OAUTH_TOKEN" ]) (
      lib.attrNames (cfg.environment // acfg.environment // acfg.secretEnv)
    );
  compactionDefaults =
    acfg:
    lib.optionalAttrs
      (
        cfg.compactionModel != null
        && hasAnthropicCredential acfg
        && !(cfg.settings ? auxiliary.compression)
        && !(acfg.settings ? auxiliary.compression)
      )
      {
        auxiliary.compression = {
          provider = "anthropic";
          model = cfg.compactionModel;
        };
      };
  # Also under both: the memory settings of the gateway and dashboard
  # processes (options.nix, memoryBudget).
  # - runtime.malloc_arena_max 2 (hermes' default 4): hermes applies it
  #   in-process to its server processes only (mallopt before the first
  #   thread, hermes_cli/resource_limits.py), so tool commands and MCP
  #   servers keep glibc's default; an exported MALLOC_ARENA_MAX would
  #   reach all of them. Most allocations are GIL-serialised Python; 2
  #   keeps the native threads (sqlite, tokio) from fanning out into more
  #   arenas, each keeping its own free pages. No trim threshold: hermes
  #   already malloc_trim(0)s at idle boundaries (context.memory_trim).
  # - agent.agent_cache.memory_high_mb: the gateway's transcript-shedding
  #   budget, 65 % of memoryBudget like hermes' "auto" does of a cgroup
  #   limit (the units have none; "auto" also drops budgets under 512
  #   MiB). It is compared with the whole unit's
  #   anonymous memory, tool processes included. Only the gateway reads it;
  #   a host or agent setting of it wins.
  memoryDefaults =
    acfg:
    {
      runtime.malloc_arena_max = 2;
    }
    // lib.optionalAttrs (acfg.memoryBudget != null) {
      agent.agent_cache.memory_high_mb = acfg.memoryBudget * 65 / 100;
    }
    # The on-demand dashboard's idle exit (options.nix, dashboardIdleExit).
    // lib.optionalAttrs (acfg.dashboardIdleExit != null) {
      dashboard.idle_exit_seconds = acfg.dashboardIdleExit;
    };
  # Also under both: a conversation id on every request to an Anthropic
  # gateway (ANTHROPIC_BASE_URL on another host than api.anthropic.com,
  # e.g. TeamClaude). hermes sends none by default, so a gateway that pools
  # several accounts cannot keep a conversation on the account holding its
  # prompt cache: TeamClaude moved infra's requests to another account on
  # 3,016 of 5,595 consecutive calls (2026-12-14..21), each move re-writing
  # the whole prompt (cache read 10k of 100-270k), about 30M excess cache
  # write tokens a week for infra alone. hermes' opt-in
  # providers.<name>.session_affinity_header (agent/opencode_affinity.py)
  # adds the header to every main and auxiliary request sent to the
  # entry's URL, keyed by the rotation-stable conversation root;
  # x-claude-code-session-id is the header TeamClaude pins on
  # (src/server.js clientSessionId, narrowed per conversation by
  # src/conversation.js). The entry holds no credential: the anthropic
  # route still resolves to env:ANTHROPIC_TOKEN at the gateway, unchanged.
  # Side effect: it is listed in /model and doctor as anthropic-gateway, a
  # keyless route that only gets a 401 when picked (`enabled: false` would
  # also turn the header off). A host or agent setting of a leaf wins;
  # `providers.anthropic-gateway = null` drops it. The URL is read in
  # agentEnv's order (environment, homeEnvironment, the agent's).
  gatewayAffinityDefaults =
    acfg:
    let
      url = (cfg.environment // cfg.homeEnvironment // acfg.environment).ANTHROPIC_BASE_URL or null;
      m = if url == null then null else builtins.match "[a-zA-Z]+://([^/:]*).*" url;
      host = if m == null then null else lib.toLower (lib.head m);
    in
    lib.optionalAttrs (url != null && host != "api.anthropic.com") {
      providers.anthropic-gateway = {
        base_url = url;
        session_affinity_header = "x-claude-code-session-id";
      };
    };
  settingsFor =
    acfg:
    let
      merged = lib.recursiveUpdate (lib.recursiveUpdate (
        lib.recursiveUpdate (lib.recursiveUpdate (memoryDefaults acfg) (compactionDefaults acfg)) (
          gatewayAffinityDefaults acfg
        )
      ) cfg.settings) acfg.settings;
      plugins = lib.unique ((cfg.settings.plugins.enabled or [ ]) ++ (acfg.settings.plugins.enabled or [ ]));
    in
    lib.recursiveUpdate merged (
      {
        skills.external_dirs = lib.unique (
          cfg.skillDirs ++ acfg.skillDirs ++ (merged.skills.external_dirs or [ ])
        );
      }
      // lib.optionalAttrs (plugins != [ ]) { plugins.enabled = plugins; }
    );

  # The skill roots as config.yaml names them: every store path in
  # skills.external_dirs becomes a stable directory of root's,
  # hlib.skillsDir <agent>/<key>, that hermes-skills-<agent> (./agents.nix)
  # fills with a real copy of it. A store path changes with every edit of a
  # skill's text, and config.yaml sits in the managed dir whose store path
  # is in the gateway unit's environment (HERMES_MANAGED_DIR), and for a
  # lockedConfig agent in hermes-locked-<agent>'s pins: each skill edit
  # restarted the gateway on the next switch, ending its running turns and
  # subagents (som, 2026-12: 36 of 58 switches restarted infra's gateway
  # for that alone, mostly hyperconfig-map, whose generated references
  # change with nearly every commit). Now only adding or removing a root
  # changes config.yaml.
  #
  # Copies, not symlinks: hermes caches the RESOLVED external dirs per
  # config.yaml version (agent/skill_utils.py, get_external_skills_dirs),
  # so a link farm would keep serving the old store path, and it warns
  # about a SKILL.md that resolves outside those dirs
  # (tools/skills_tool.py, _log_security_warnings). An updated copy is
  # picked up live: hermes re-reads skills against a content-signature
  # manifest (agent/prompt_builder.py, _build_skills_manifest).
  #
  # The key is the store path's name without its hash, plus the subpath
  # when it is not the usual share/skills (an agent skill's root is
  # agent-skill-<name>), so it never carries the hash. Two roots with the
  # same key get -2, -3, ... in list order. Entries that are no store path
  # stay as they are. The stable path carries no string context: config.yaml
  # must not depend on the skill derivations.
  skillCopies =
    user: acfg:
    let
      storePrefix = "${builtins.storeDir}/";
      keyOf =
        s:
        let
          parts = lib.filter (p: p != "") (lib.splitString "/" (lib.removePrefix storePrefix s));
          base = lib.head parts;
          name = builtins.substring 33 (lib.stringLength base) base;
          sub = lib.concatStringsSep "/" (lib.tail parts);
          raw = name + lib.optionalString (sub != "" && sub != "share/skills") "-${sub}";
        in
        lib.replaceStrings [ "/" ] [ "-" ] raw;
      step =
        acc: entry:
        let
          s = builtins.unsafeDiscardStringContext entry;
          base = keyOf s;
          free = n: if acc.used ? "${base}-${toString n}" then free (n + 1) else "${base}-${toString n}";
          key = if acc.used ? ${base} then free 2 else base;
        in
        if !lib.hasPrefix storePrefix s then
          acc // { list = acc.list ++ [ { inherit entry; } ]; }
        else
          {
            used = acc.used // { ${key} = true; };
            list = acc.list ++ [
              {
                inherit key;
                source = entry;
                entry = "${hlib.skillsDir user}/${key}";
              }
            ];
          };
    in
    (lib.foldl' step {
      used = { };
      list = [ ];
    } ((settingsFor acfg).skills.external_dirs or [ ])).list;

  # One agent's config.yaml settings: settingsFor with the skill roots'
  # stable paths (skillCopies) and the workspace as the terminal's cwd.
  # settingsFile is the same as a store file.
  agentSettings =
    user: acfg:
    lib.recursiveUpdate
      (lib.recursiveUpdate {
        terminal.cwd = hlib.workspace user;
      } (settingsFor acfg))
      {
        skills.external_dirs = map (c: c.entry) (skillCopies user acfg);
      };
  settingsFile =
    user: acfg:
    pkgs.writeText "hermes-settings-${user}.json" (builtins.toJSON (agentSettings user acfg));

  # Non-secret .env entries. HERMES_SANDBOX rides here too: hermes loads
  # .env with override=True, so the unit environment alone would not hold.
  # The gateway exports .env to every tool process, so homeEnvironment
  # reaches them too, its `$HOME` resolved here rather than left to how
  # hermes parses .env.
  agentEnv =
    user: home: acfg:
    cfg.environment
    // lib.mapAttrs (_: lib.replaceStrings [ "$HOME" ] [ home ]) cfg.homeEnvironment
    // acfg.environment
    // {
      HERMES_SANDBOX = (runtime user home acfg).env.HERMES_SANDBOX;
    };
  # One .env line. A value with a space or another shell-special character
  # is single-quoted, so the file can be sourced (`set -a; . .env`) as well
  # as read by hermes' python-dotenv, which takes a single-quoted value
  # literally too. Surrounding whitespace goes first (dotenv strips it from
  # an unquoted value). Values holding `'`, `\`, `$` or a line break stay as
  # they were: the parsers would read any quoting of those differently.
  envLine =
    k: v:
    let
      t = lib.strings.trim v;
    in
    if
      builtins.match "[-A-Za-z0-9_@%+=:,/.]*" t != null
      || lib.any (c: lib.hasInfix c t) [
        "'"
        "\\"
        "$"
        "\n"
        "\r"
      ]
    then
      "${k}=${if builtins.match "[-A-Za-z0-9_@%+=:,/.]*" t != null then t else v}"
    else
      "${k}='${t}'";
  envBlock =
    user: home: acfg:
    lib.concatStringsSep "\n" (lib.mapAttrsToList envLine (agentEnv user home acfg));

  # `bash` for the agent's tools: raises its own oom_score_adj to
  # oom.toolScoreAdjust (never lowers it), then execs the real bash with
  # the same arguments ($0 is the wrapper's path, as for any script), so
  # tools are the kernel OOM killer's choice before the gateway whose
  # cgroup they share (options.nix). -p: the wrapper itself reads no
  # $BASH_ENV or imported functions; the real bash does, as before. Not in
  # a job that is to be ended last (AGENT_RUN_LAST, ./long-jobs/agent-run.py):
  # it is no part of the gateway's cgroup and has its own value. A
  # login shell named "-bash" by its caller becomes a plain one.
  toolBash = pkgs.writeTextFile {
    name = "hermes-tool-bash";
    destination = "/bin/bash";
    executable = true;
    text = ''
      #!${pkgs.bash}/bin/bash -p
      if [ -z "''${AGENT_RUN_LAST:-}" ] && read -r __adj < /proc/self/oom_score_adj 2>/dev/null && [ "$__adj" -lt ${toString cfg.oom.toolScoreAdjust} ]; then
        echo ${toString cfg.oom.toolScoreAdjust} > /proc/self/oom_score_adj 2>/dev/null || :
      fi
      unset __adj
      exec -a "$0" ${pkgs.bash}/bin/bash "$@"
    '';
  };

  # `systemd-run` for the agent: a transient timer of its user manager does
  # not survive a restart, so that use gets a hint (stderr) at agent-run
  # (./long-jobs.nix). All else, hermes' own scopes too, goes straight to the
  # real one, in the same process.
  timerHint = pkgs.writeTextFile {
    name = "hermes-systemd-run";
    destination = "/bin/systemd-run";
    executable = true;
    text = ''
      #!${pkgs.bash}/bin/bash -p
      user= timer=
      for a in "$@"; do
        case $a in
          --) break ;;
          --user) user=1 ;;
          --on-calendar | --on-calendar=* | --on-active | --on-active=* | --on-boot | --on-boot=* | --on-startup | --on-startup=* | --on-unit-active | --on-unit-active=* | --on-unit-inactive | --on-unit-inactive=*) timer=1 ;;
        esac
      done
      if [ -n "$user" ] && [ -n "$timer" ]; then
        echo "hint: this timer is gone without a word after a restart of the host or container. For a job use: agent-run --name NAME --at 'YYYY-MM-DD HH:MM' (or --in 3h) -- COMMAND (skill long-jobs)" >&2
      fi
      exec ${systemd}/bin/systemd-run "$@"
    '';
  };

  # ./tool-sandbox.c, for agents with toolSandbox (./tool-sandbox.nix).
  toolSandboxBin = pkgs.runCommandCC "hermes-tool-sandbox" { } ''
    mkdir -p $out/bin
    $CC -O2 -Wall -Werror -o $out/bin/hermes-tool-sandbox ${./tool-sandbox.c}
  '';
  # The agent's `bash`: toolBash, or with toolSandbox the same OOM step
  # followed by the confined real bash (./tool-sandbox.nix says what it
  # sees). `home` is the account home, the shells' only writable place
  # besides /tmp and toolSandbox.readWrite.
  toolBashFor =
    user: home: acfg:
    let
      sb = acfg.toolSandbox;
      stateDir = hlib.stateDir user;
      hermesHome = if acfg.lockedConfig then hlib.lockedHermesHome user else "${stateDir}/.hermes";
      arg = flag: paths: lib.concatMapStrings (p: " ${flag} ${lib.escapeShellArg p}") paths;
    in
    if !sb.enable then
      toolBash
    else
      pkgs.writeTextFile {
        name = "hermes-tool-bash-${user}";
        destination = "/bin/bash";
        executable = true;
        text = ''
          #!${pkgs.bash}/bin/bash -p
          if read -r __adj < /proc/self/oom_score_adj 2>/dev/null && [ "$__adj" -lt ${toString cfg.oom.toolScoreAdjust} ]; then
            echo ${toString cfg.oom.toolScoreAdjust} > /proc/self/oom_score_adj 2>/dev/null || :
          fi
          unset __adj
          # Every key of the agent's .env leaves the environment (hermes
          # loads it into its own; its scrub misses names only an MCP
          # server's headers use).
          while IFS= read -r __l; do
            __k=''${__l%%=*}; __k=''${__k#export }
            [[ $__k =~ ^[A-Za-z_][A-Za-z0-9_]*$ && $__k != PATH && $__k != HOME ]] && unset "$__k"
          done < ${lib.escapeShellArg "${hermesHome}/.env"} 2>/dev/null || :
          unset __l __k
          exec ${toolSandboxBin}/bin/hermes-tool-sandbox${
            arg "--rox" [
              "/nix/store"
              "/run/current-system"
              "${stateDir}/.venv"
            ]
          }${
            arg "--ro" (
              [
                home
                "/etc"
                "/proc"
                "/sys"
              ]
              ++ sb.readOnly
            )
          }${
            arg "--rw" (
              [
                "/dev"
                # not the whole home: its ~/.config (user units,
                # environment.d) and ~/.ssh run unconfined later
                (hlib.workspace user)
                "${home}/.cache/hermes-terminal"
                "/tmp"
                "/var/tmp"
              ]
              ++ sb.readWrite
            )
          }${arg "--connect-tcp" (map toString sb.tcpPorts)}${
            arg "--unset" (lib.attrNames acfg.secretEnv)
          } -- ${pkgs.bash}/bin/bash "$@"
        '';
      };

  basePackages = with pkgs; [
    git
    curl
    wget
    jq
    ripgrep
    fd
    file
    unzip
    zip
    gnutar
    xz
    # A build toolchain lets pip compile the odd sdist. binutils also
    # provides the `ld`. ctypes.util.find_library needs that `ld`.
    gcc
    gnumake
    pkg-config
    binutils
    pandoc
    poppler-utils
    ffmpeg
    imagemagick
    sqlite
    yt-dlp
    w3m
    nodejs
    uv
  ];

  # What an agent process runs with, for the units and the `hermes` shim.
  # `home` is the account's home (users.users.<user>.home); this file has
  # no `config`.
  runtime =
    user: home: acfg:
    let
      stateDir = hlib.stateDir user;
    in
    {
      inherit stateDir;
      env = {
        # The account home: hermes-desktop's SSH connection writes its
        # session token under the SSH login home, and `hermes serve`
        # accepts it only under Path.home().
        HOME = home;
        # A lockedConfig agent's is elsewhere (./locked-config.nix).
        HERMES_HOME = if acfg.lockedConfig then hlib.lockedHermesHome user else "${stateDir}/.hermes";
        # No HERMES_MANAGED: it locks every setting (hermes_cli/config.py,
        # is_managed). ./agents.nix locks only the Nix keys, through
        # HERMES_MANAGED_DIR.

        # Skills read this to tell a sandboxed agent from a native one.
        HERMES_SANDBOX = "none";
        # No LD_LIBRARY_PATH: only the venv's interpreter gets the wheel
        # libs, from its own wrapper (../../lib/python-venv.nix); here it
        # would reach every program the agent runs.
        # execute_code runs its scripts with the VIRTUAL_ENV python, else
        # with hermes' own sealed interpreter, which lacks the venv's
        # libraries (tools/code_execution_env.py, _resolve_child_python).
        VIRTUAL_ENV = "${stateDir}/.venv";
      }
      # A .container-mode file in $HERMES_HOME sends every `hermes` run
      # into a container, whatever it names (hermes_cli/config.py,
      # get_container_exec_info); a locked agent can still create one, so
      # hermes is told to ignore it. HERMES_DEV does nothing else there.
      // lib.optionalAttrs acfg.lockedConfig {
        HERMES_DEV = "1";
        # claude-auth's bootstrap (../claude-auth) otherwise puts the
        # first of $HERMES_HOME/patches and ~/.hermes/patches (the
        # agent's) that holds anthropic_billing_bypass.py first on
        # sys.path, in every hermes process. An explicit dir wins
        # outright; this one is root's, immutable and empty
        # (./locked-config.nix), and the patch itself loads from
        # claude-auth's PYTHONPATH.
        HERMES_PATCHES_DIR = "${hlib.lockedHermesHome user}/patches";
      };
      # venv root first, so python and pip resolve to the writable
      # interpreter. systemd appends /bin to every `path` entry, so this
      # is the venv ROOT, not its bin dir.
      path = [
        "${stateDir}/.venv"
        hermesPackage
        # Before pkgs.bash: hermes runs every tool command through the
        # first `bash` on PATH (options.nix, oom.toolScoreAdjust; with
        # toolSandbox confined, ./tool-sandbox.nix).
        (toolBashFor user home acfg)
        pkgs.bash
        timerHint
        pkgs.coreutils
        pkgs.git
      ]
      ++ basePackages
      ++ cfg.extraPackages
      # The agent's own packages by a path that never changes (agentTools
      # below): their store paths here would restart the gateway and the
      # dashboard, and stop every subagent, at each new build of a CLI.
      ++ lib.optional (acfg.extraPackages != [ ]) "/etc/${agentToolsEtc user}"
      # The agent's own scripts in ~/.local/bin: behind the tools above, before
      # the system's and the profile's. (One that found it missing on PATH made
      # ~/.nix-profile/bin by hand instead, which broke `nix profile`.)
      ++ [ "${home}/.local" ];
    };

  # agents.<name>.extraPackages as one directory under /etc (./agents.nix
  # links it), so a switch changes what the running agent finds on PATH
  # without touching its units. Earlier packages win, as on a PATH.
  agentToolsEtc = user: "hyperhermes/tools/${user}";
  agentTools =
    user: acfg:
    pkgs.buildEnv {
      name = "hermes-agent-tools-${user}";
      # as strings: a package's meta.priority would outrank the order
      paths = map (p: "${lib.getBin p}") acfg.extraPackages;
      pathsToLink = [
        "/bin"
        "/sbin"
      ];
      ignoreCollisions = true;
    };

  # The agent's seed-once model: its own initialModel, else the host-wide
  # one (null: none).
  initialModelFor = acfg: if acfg.initialModel != null then acfg.initialModel else cfg.initialModel;

  # config.yaml's `model` from initialModelFor.
  initialModelSettings =
    acfg:
    let
      m = initialModelFor acfg;
    in
    lib.filterAttrs (_: v: v != null) {
      inherit (m) provider base_url;
      default = m.default;
    };

  # Seed-once model. This writes to config.yaml only when no model is
  # configured. Then it writes a sentinel. So it never clobbers the user's
  # runtime /model choice. It runs in preStart, after config.yaml exists.
  # The Nix settings never contain model keys.
  modelSeedScript =
    acfg: stateDir:
    lib.optionalString (initialModelFor acfg != null) ''
      sentinel=${stateDir}/.hermes/.model-seeded
      if [ ! -e "$sentinel" ]; then
        ${pkgs.python3.withPackages (ps: [ ps.pyyaml ])}/bin/python3 - \
          ${stateDir}/.hermes/config.yaml <<'SEED'
      import sys, os, yaml
      path = sys.argv[1]
      data = {}
      if os.path.exists(path):
          with open(path) as f:
              data = yaml.safe_load(f) or {}
      if not data.get("model"):
          data["model"] = ${builtins.toJSON (initialModelSettings acfg)}
          with open(path, "w") as f:
              yaml.dump(data, f, default_flow_style=False)
      SEED
        touch "$sentinel"
      fi
    '';

  # The seed writes once, so a new initialModel would reach only new agents:
  # configs (home and profiles) still on one of its `supersedes` ids move to
  # it, once per config and new default (./model-supersede.py).
  modelSupersede = pkgs.writers.writePython3 "hermes-model-supersede" {
    libraries = [ pkgs.python3Packages.ruamel-yaml ];
    flakeIgnore = [ "E501" ];
  } (builtins.readFile ./model-supersede.py);
  modelSupersedeScript =
    acfg: stateDir:
    let
      m = initialModelFor acfg;
    in
    lib.optionalString (m != null && m.supersedes != [ ]) ''
      ${modelSupersede} ${lib.escapeShellArgs [
        m.provider
        m.default
        (lib.concatStringsSep "," m.supersedes)
      ]} ${stateDir}/.hermes/config.yaml ${stateDir}/.hermes/profiles/*/config.yaml || true
    '';

  # Strip interpreter-hijacking keys from the writable .env. The gateway
  # imports .env into its process env, and every subprocess inherits it. A
  # persisted PYTHONPATH shadows the venv with the gateway's sealed cp312
  # venv, which causes wrong-ABI imports. The agent can write these keys,
  # so drop them before every start.
  #
  # Then rewrite the credential block (secretEnv, delivered as systemd
  # credentials). hermes loads .env with override=True, which beats the
  # process env, and CLI sessions read .env directly, so credentials must
  # land here. Strip-then-append keeps rotated or removed keys from going
  # stale. The block markers keep their pre-hyperhermes name: deployed
  # .env files carry them.
  envRewriteScript = stateDir: ''
    env_file=${stateDir}/.hermes/.env
    touch "$env_file"
    ${pkgs.gnused}/bin/sed -i -E \
      '/^(export[[:space:]]+)?(PYTHONPATH|PYTHONHOME|PYTHONSTARTUP|NIX_PYTHONPATH)=/d' \
      "$env_file"
    ${pkgs.gnused}/bin/sed -i \
      '/^# BEGIN hermes-native credentials$/,/^# END hermes-native credentials$/d' \
      "$env_file"
    if [ -n "''${CREDENTIALS_DIRECTORY:-}" ]; then
      {
        echo "# BEGIN hermes-native credentials"
        for f in "$CREDENTIALS_DIRECTORY"/*; do
          [ -f "$f" ] || continue
          v=$(cat "$f")
          # Quoted as envLine above, so the file stays sourceable.
          t=$(printf '%s' "$v" | ${pkgs.gnused}/bin/sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')
          case $t in
            *[\'\\\$]* | *$'\n'* | *$'\r'* | "") printf '%s=%s\n' "$(basename "$f")" "$v" ;;
            *[!-A-Za-z0-9_@%+=:,/.]*) printf "%s='%s'\n" "$(basename "$f")" "$t" ;;
            *) printf '%s=%s\n' "$(basename "$f")" "$t" ;;
          esac
        done
        echo "# END hermes-native credentials"
      } >> "$env_file"
    fi
  '';
}
