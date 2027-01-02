# The agent units and the `hermes` shim. Per agent, the gateway and the
# web dashboard run on the host as the owner. No systemd sandboxing
# beyond the opt-in syscall/namespace hardening (options.nix,
# hardening.enable), which also covers the owner's user manager: the
# agent keeps the whole home, bus and host tools.
{ hermes-agent }:
{
  config,
  lib,
  pkgs,
  utils,
  ...
}:
let
  cfg = config.services.hyperhermes;
  hlib = import ../../lib/core.nix { inherit lib; };
  ac = import ./agent-config.nix {
    inherit
      lib
      pkgs
      hlib
      cfg
      ;
    systemd = config.systemd.package;
  };
  pythonVenv = import ../../lib/python-venv.nix { inherit lib pkgs; };

  # Upstream's deep merge: Nix keys win, keys the user added through the
  # dashboard survive.
  # (./config-merge.py: the same merge for the home and all its profiles
  # in one process, and stale store-path MCP servers dropped.)
  configMerge = pkgs.writers.writePython3 "hermes-config-merge" {
    libraries = [ pkgs.python3Packages.ruamel-yaml ];
    flakeIgnore = [ "E501" ];
  } (builtins.readFile ./config-merge.py);

  # Hermes' managed scope (hermes_cli/managed_scope.py) for one agent:
  # config.yaml and .env in a directory the owner cannot write. Hermes
  # overlays both on the user's files and refuses a dashboard or CLI
  # write to a key they pin. So exactly the Nix-declared keys are
  # locked, and every other key stays the user's. Each agent gets its
  # own directory through HERMES_MANAGED_DIR, because /etc/hermes would
  # pin one set of values for every agent on the host.
  #
  # The store is world-readable, and so is this directory. It holds no
  # secret: the secretEnv credentials stay in the owner's 0600 .env
  # (ac.envRewriteScript).
  managedDirFor =
    user: ucfg:
    pkgs.runCommand "hermes-managed-${user}"
      {
        envText = ac.envBlock user config.users.users.${user}.home ucfg + "\n";
        passAsFile = [ "envText" ];
      }
      ''
        mkdir $out
        # JSON is YAML, so the settings file is the managed config.yaml.
        cp ${ac.settingsFile user ucfg} $out/config.yaml
        cp "$envTextPath" $out/.env
      '';

  # The session bus and XDG runtime dir of the owner. A system unit gets
  # neither from systemd, and the uid is runtime-allocated, so the wrapper
  # resolves them. The owner's account lingers, so its user manager, and
  # /run/user/<uid> with it, is up from boot.
  withSession = pkgs.writeShellScript "hermes-session-env" ''
    uid=$(${pkgs.coreutils}/bin/id -u)
    export XDG_RUNTIME_DIR="/run/user/$uid"
    export DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus"
    exec "$@"
  '';

  # Hermes copies its bundled skills from the store into
  # $HERMES_HOME/skills/<category>/<name> and keeps the store's
  # read-only modes. When upstream moves a skill to another category,
  # hermes renames the old copy (tools/skills_sync.py,
  # _recover_renamed_skill), but renaming a directory to another parent
  # needs write access to the directory itself, for its "..". The rename
  # fails, shutil.move falls back to copy-then-delete, the delete fails
  # too, and both copies stay. Two skills of one name make skill_view
  # refuse with "Ambiguous skill name". Hermes never retries: the new
  # copy exists from then on.
  #
  # So before every start, once the new copy is in place, drop the old
  # one if it is still hermes' own: its name is in .bundled_manifest and
  # no entry under it carries a write bit. A byte comparison would not
  # do, as the old copy holds the old release's text. Hermes copies
  # bundled skills read-only, and an edit by the user or the agent needs
  # a write bit. A skill the user wrote or touched is therefore never
  # removed. While the new copy is missing, the old one stays, because
  # hermes takes a skill in its manifest but missing on disk as deleted
  # by the user and would not install it again.
  pruneMovedBundledSkills = pkgs.writeShellScript "hermes-prune-moved-bundled-skills" ''
    PATH=${
      lib.makeBinPath [
        pkgs.coreutils
        pkgs.findutils
        pkgs.gnugrep
      ]
    }
    bundled=$1
    skills=$2
    manifest=$skills/.bundled_manifest
    [ -d "$bundled" ] && [ -f "$manifest" ] || exit 0
    for md in "$bundled"/*/*/SKILL.md; do
      [ -e "$md" ] || continue
      src=''${md%/SKILL.md}
      name=''${src##*/}
      category=''${src%/*}
      category=''${category##*/}
      [ -d "$skills/$category/$name" ] || continue
      cut -d: -f1 "$manifest" | grep -qxF -- "$name" || continue
      for old in "$skills"/*/"$name"; do
        [ "$old" != "$skills/$category/$name" ] && [ -d "$old" ] && [ ! -L "$old" ] || continue
        [ -z "$(find "$old" -perm /222 -print -quit)" ] || continue
        if chmod -R u+w "$old" && rm -rf "$old"; then
          echo "removed stale copy $old of bundled skill $category/$name"
        else
          echo "could not remove stale copy $old of bundled skill $category/$name" >&2
        fi
      done
    done
    exit 0
  '';

  # hermes-skills-<agent>: root's real copies of the agent's Nix skill
  # roots at the stable paths config.yaml names (./agent-config.nix,
  # skillCopies). $1 is the agent's directory, $2 a file of "<key>
  # <store path>" lines. Each copy is dereferenced (cp -L), root's, dirs
  # and executables 0755, other files 0644, so the agent reads its Nix
  # skills but cannot change them (the lockedConfig promise, and the
  # store's own for the others). Root copies inside a sandbox that shows
  # it the store and its own directory only, so a link out of the store
  # finds nothing to copy; on top of that, a root with any entry (followed
  # through links, as cp -L does) resolving outside the store is refused
  # with a message and the unit fails. It is built
  # beside the live one and swapped in with one rename (renameat2
  # RENAME_EXCHANGE through mv --exchange), so hermes never sees a
  # half-written root. A root whose store path and copying script are
  # the ones already used (.sources/<key>) is left alone; a key no
  # longer listed goes.
  syncSkills = pkgs.writeShellScript "hermes-sync-skills" ''
    set -euo pipefail
    # The symlink check's loop runs in this shell, so it can set $escape.
    shopt -s lastpipe
    PATH=${
      lib.makeBinPath [
        pkgs.coreutils
        pkgs.findutils
      ]
    }
    dir=$1
    list=$2
    umask 0022
    install -d -m 0755 -o 0 -g 0 ${hlib.skillsRoot} "$dir" "$dir/.sources"
    # Whatever an interrupted run left.
    find "$dir" -mindepth 1 -maxdepth 1 -name '.stage-*' -exec rm -rf {} +
    declare -A keep=()
    refused=0
    while read -r key src; do
      [ -n "$key" ] || continue
      keep[$key]=1
      stamp="$src $0"
      if [ -d "$dir/$key" ] && [ ! -L "$dir/$key" ] \
        && [ "$(cat "$dir/.sources/$key" 2>/dev/null)" = "$stamp" ]; then
        continue
      fi
      case $(realpath -e "$src") in
        ${builtins.storeDir}/*) ;;
        *) echo "hermes-skills: $key: $src is not in the store, not copied" >&2; refused=1; continue ;;
      esac
      escape=""
      find -L "$src" -print0 | while IFS= read -r -d "" l; do
        case $(realpath -e "$l" 2>/dev/null || true) in
          ${builtins.storeDir}/*) ;;
          *) escape="$escape $l" ;;
        esac
      done
      if [ -n "$escape" ]; then
        echo "hermes-skills: $key: symlinks out of the store, not copied:$escape" >&2
        refused=1
        continue
      fi
      stage=$dir/.stage-$key
      cp -rL --preserve=mode "$src" "$stage"
      chown -R 0:0 "$stage"
      chmod -R u+w,go-w,a+rX "$stage"
      if [ -d "$dir/$key" ] && [ ! -L "$dir/$key" ]; then
        mv --exchange -T "$stage" "$dir/$key"
        rm -rf "$stage"
      else
        rm -rf "$dir/$key"
        mv -T "$stage" "$dir/$key"
      fi
      printf '%s\n' "$stamp" > "$dir/.sources/$key.tmp"
      mv -T "$dir/.sources/$key.tmp" "$dir/.sources/$key"
      echo "hermes-skills: $key from $src"
    done < "$list"
    for p in "$dir"/* "$dir"/.sources/*; do
      [ -e "$p" ] || [ -L "$p" ] || continue
      key=''${p##*/}
      if [ -z "''${keep[$key]:-}" ]; then
        rm -rf "$p"
        if [ "''${p%/*}" = "$dir" ]; then echo "hermes-skills: removed $key"; fi
      fi
    done
    # A refused root fails the unit (visible in systemctl --failed and to
    # job-doctor); the gateway only Wants it and keeps running.
    exit "$refused"
  '';

  # Drops .env keys before a dashboard start (./drop-env-keys.py, which
  # reads the file the way hermes does).
  dropEnvKeys = pkgs.writers.writePython3 "hermes-drop-env-keys" {
    libraries = [ pkgs.python3Packages.python-dotenv ];
    flakeIgnore = [ "E501" ];
  } (builtins.readFile ./drop-env-keys.py);

  # Copies the home .env's hermes-native blocks into every named
  # profile's .env (./profile-env.py).
  profileEnv = pkgs.writers.writePython3 "hermes-profile-env" {
    flakeIgnore = [ "E501" ];
  } (builtins.readFile ./profile-env.py);

  # Gateway and dashboard stops during a system (or container) shutdown:
  # the budget for patches/hermes-system-shutdown-bounded-stop.patch
  # (options.nix, shutdownStopBudget). Root (`+`), so it reaches systemd's
  # private socket once D-Bus is gone; only `stopping` (a shutdown job is
  # queued) writes the marker, anything else (a deploy restart, a crash)
  # clears it, so a cancelled shutdown leaves nothing behind.
  shutdownMarker = pkgs.writeShellScript "hermes-shutdown-marker" ''
    # The units' UMask (0007) applies to `+` commands too: without this the
    # root-written marker is 0660 root:root and the agent cannot read it.
    umask 022
    marker=/run/hermes-system-stopping
    state=$(${pkgs.coreutils}/bin/timeout 5 ${config.systemd.package}/bin/systemctl is-system-running 2>/dev/null)
    if [ "$state" = stopping ]; then
      echo ${toString cfg.shutdownStopBudget} > "$marker.$$" && ${pkgs.coreutils}/bin/mv -f "$marker.$$" "$marker"
    else
      ${pkgs.coreutils}/bin/rm -f "$marker"
    fi
    exit 0
  '';
  shutdownStop = lib.optionalAttrs (cfg.shutdownStopBudget != null) {
    ExecStop = "+${shutdownMarker}";
  };

  # Gateway and dashboard: never the first victim under memory pressure,
  # while their tools are (options.nix, oom.*; the tools raise their own
  # oom_score_adj through agent-config.nix's toolBash). OOMPolicy=continue:
  # the kernel killing one tool process must not stop the whole unit
  # (systemd's default `stop` would end the gateway and every turn with it).
  # ManagedOOMPreference=avoid: systemd-oomd kills whole cgroups and takes
  # an avoided one last, should the host ever let oomd watch its slice.
  oomProtect = {
    OOMScoreAdjust = cfg.oom.gatewayScoreAdjust;
    OOMPolicy = "continue";
    ManagedOOMPreference = "avoid";
  };
  # No MemoryHigh/MemoryMax (options.nix, memoryBudget); a reservation
  # for the gateway's working set if the host asks (memoryLow).
  memoryLowOf = mib: lib.optionalAttrs (mib != null) { MemoryLow = "${toString mib}M"; };
  # agents.<name>.residentMemory: never swapped out.
  residentOf =
    mib:
    lib.optionalAttrs (mib != null) {
      MemoryMin = "${toString mib}M";
      MemorySwapMax = 0;
    };

  perUser =
    user: ucfg:
    let
      home = config.users.users.${user}.home;
      rt = ac.runtime user home ucfg;
      userManager = "user@${toString ucfg.uid}.service";
      inherit (rt) stateDir;
      hermesHome = rt.env.HERMES_HOME;
      workspace = hlib.workspace user;
      locked = ucfg.lockedConfig;
      onDemand = ucfg.dashboardIdleExit != null;
      venv = pythonVenv.mkUnit {
        suffix = "-${user}";
        inherit user stateDir;
        group = "users";
        python = pkgs.python3;
        packages = cfg.pythonPackages;
      };
      # HERMES_MANAGED in .env would lock the whole install, and
      # HERMES_MANAGED_DIR would move the managed scope away from the Nix
      # keys. The agent can write its .env, so both go before every start.
      dropManagedKeys = ''
        ${pkgs.gnused}/bin/sed -i -E '/^(export[[:space:]]+)?HERMES_MANAGED(_DIR)?=/d' "$env_file"
      '';
      unitEnv = rt.env // {
        # Background terminal jobs start through $SHELL, not PATH's bash:
        # the same OOM-raising wrapper (options.nix, oom.toolScoreAdjust).
        SHELL = "${ac.toolBashFor user home ucfg}/bin/bash";
        HERMES_MANAGED_DIR = "${managedDirFor user ucfg}";
        # Only this unit runs the agent's gateway; cron workers, the CLI,
        # the TUI and Desktop wait for it instead of starting their own
        # (patches/hermes-gateway-managed-unit-only.patch). The shim and
        # the dashboard carry it too, and hermes passes it on to every
        # child (cron workers, tool commands).
        HERMES_GATEWAY_MANAGED_UNIT = "hermes-agent-${user}.service";
        # The home that unit's gateway serves (and the profiles it
        # multiplexes), also for a process that moved HERMES_HOME.
        HERMES_GATEWAY_MANAGED_HOME = hermesHome;
      };
      # Before every start: end a gateway of this home that runs outside
      # the unit (./reap-stray-gateway.py). Never fails the start.
      reapStrayGateway = ''
        ${pkgs.python3}/bin/python3 -P ${./reap-stray-gateway.py} ${hermesHome} hermes-agent-${user}.service 30 \
          || echo "hermes: stray-gateway check failed; starting anyway" >&2
      '';
      # Before every start: apply (or drop, when they no longer match)
      # memory writes the background review staged for /memory approve,
      # once memory.background_consolidation is "auto"
      # (./replay-memory-pending.py). For the home and each named profile,
      # 30 s for all of them together (the unit's TimeoutStartSec below);
      # a failure or timeout never blocks the start.
      replayMemoryHomes = pkgs.writeShellScript "hermes-replay-memory-pending" ''
        shopt -s nullglob
        for memory_home in "$1" "$1"/profiles/*; do
          pending=("$memory_home"/pending/memory/*.json)
          [ ''${#pending[@]} -gt 0 ] || continue
          HERMES_HOME="$memory_home" ${ac.hermesPackage.hermesVenv}/bin/python3 -P ${./replay-memory-pending.py} "$memory_home" \
            || echo "hermes: replaying staged memory writes in $memory_home failed" >&2
        done
      '';
      replayMemoryPending = ''
        ${pkgs.coreutils}/bin/timeout 30s ${replayMemoryHomes} ${hermesHome} \
          || echo "hermes: replaying staged memory writes failed or timed out; starting anyway" >&2
      '';
      # Hermes reads a named profile's own .env only, so the blocks the
      # preStart (core's and the features') wrote into the home's .env go
      # into each profile's too: at the end of every start, and through
      # hermes-profile-env-<agent>.path whenever profiles/ changes, so a
      # profile created while the gateway runs has them within a second.
      # As the agent, which owns all of these files. Not for lockedConfig:
      # its profiles/ is root's, immutable and empty (./locked-config.nix).
      # A profile's own keys win over the copied blocks (./profile-env.py).
      # It also links the home's store plugins into each profile and
      # seeds or rewrites the profileSkills (options.nix).
      profileSpec = pkgs.writeText "hermes-profile-spec-${user}.json" (
        builtins.toJSON {
          skills = lib.mapAttrs (
            _: lib.mapAttrs (_: s: {
              source = "${s.source}";
              inherit (s) managed;
            })
          ) ucfg.profileSkills;
        }
      );
      syncProfiles = "${profileEnv} ${hermesHome} ${profileSpec}";
      # The same for a profile created while the gateway runs
      # (hermes-profile-env-<agent>): its .env blocks, plugins and skills
      # (above), then the Nix settings merged into its config.yaml, as the
      # preStart does for every profile. Without the merge a new profile
      # had none of them (no hyperhermes plugin such as vault-request, no
      # skills.external_dirs) until the gateway's next restart.
      syncNewProfiles = pkgs.writeShellScript "hermes-profile-sync-${user}" ''
        rc=0
        ${syncProfiles} || rc=$?
        shopt -s nullglob
        profiles=(${hermesHome}/profiles/*/config.yaml)
        if [ ''${#profiles[@]} -gt 0 ]; then
          ${configMerge} ${ac.settingsFile user ucfg} - "''${profiles[@]}" || rc=$?
        fi
        exit $rc
      '';
      # Entries created, renamed or removed in profiles/ (hermes publishes a
      # new profile by renaming its staging directory in), one that lands
      # while the sync runs included (../../lib/watched-path.nix). The sync
      # writes inside the profiles only, never in profiles/ itself.
      # Not for a paused agent, of which nothing runs (./paused.nix): the
      # gateway's start syncs its profiles when it resumes.
      watchProfiles = !locked && !ucfg.paused;
      profileWatch = hlib.watchedPath {
        name = "hermes-profile-env-${user}";
        description = "Watch the profiles of ${user} for new ones";
        wantedBy = [ "multi-user.target" ];
        paths = [ "${hermesHome}/profiles" ];
        service = {
          description = "hermes-native .env blocks into the profiles of ${user}";
          unitConfig.RequiresMountsFor = mounts;
          serviceConfig = {
            Type = "oneshot";
            User = user;
            Group = "users";
            ExecStart = syncNewProfiles;
            UMask = "0077";
          }
          // hardening
          // cfg.backendBindRules user;
        };
      };
      # "<key> <store path>" per Nix skill root (ac.skillCopies), for
      # hermes-skills-<agent>.
      skillList = pkgs.writeText "hermes-skills-${user}" (
        lib.concatMapStrings (c: "${c.key} ${c.source}\n") (
          lib.filter (c: c ? key) (ac.skillCopies user ucfg)
        )
      );
      # Opt-in hardening of both units (options.nix, hardening).
      hardening = lib.optionalAttrs cfg.hardening.enable cfg.hardening.serviceConfig;
      mounts = [
        stateDir
        home
      ]
      ++ lib.optional locked hermesHome;
      # The user's private /tmp, as in their own sessions (perUserTmp).
      # No "-": with per-user tmp on, a missing instance must stop the unit,
      # not quietly put it on the shared /tmp.
      userTmpBinds = lib.optionals cfg.perUserTmp [
        "/tmp/.inst/${user}:/tmp"
        "/var/tmp/.inst/${user}:/var/tmp"
      ];
      # Upstream's activation for one state dir, run as the owner before
      # every start. The state dir is owner-owned, so no root is needed.
      agentPreStart = ''
        ${reapStrayGateway}
        umask 0077
        mkdir -p ${hermesHome}/cron ${hermesHome}/sessions ${hermesHome}/logs \
          ${hermesHome}/memories ${hermesHome}/plugins ${workspace}
        # The managed scope pins these keys and wins over this file. The
        # merge keeps them in the file the dashboard's raw editor shows.
        # Named profiles (profiles/<name>/config.yaml) get the same merge:
        # hermes overlays the managed scope on a profile's config too, but
        # its skills loader reads the profile's file alone
        # (agent/skill_utils.py, _load_raw_config), so without this a
        # profile never sees skills.external_dirs. A profile hermes has
        # not written a config.yaml for yet is left alone. All of them in
        # one process (./config-merge.py).
        ${configMerge} ${ac.settingsFile user ucfg} ${hermesHome}/config.yaml \
          ${hermesHome}/profiles/*/config.yaml
        # The same keys as the managed .env. Hermes loads that file after
        # this one, so the managed values win; this copy lets the
        # dashboard list them. Strip, then append, like the credential
        # block. Keys the user or the agent added stay.
        env_file=${hermesHome}/.env
        touch "$env_file"
        ${pkgs.gnused}/bin/sed -i \
          '/^# BEGIN hermes-native environment$/,/^# END hermes-native environment$/d' \
          "$env_file"
        ${dropManagedKeys}
        {
          echo "# BEGIN hermes-native environment"
          cat <<'HERMES_NIX_ENV_EOF'
        ${ac.envBlock user home ucfg}
        HERMES_NIX_ENV_EOF
          echo "# END hermes-native environment"
        } >> "$env_file"
        ${ac.envRewriteScript stateDir}
        ${ac.modelSeedScript ucfg stateDir}
        ${ac.modelSupersedeScript ucfg stateDir}
        ${pruneMovedBundledSkills} ${ac.hermesPackage}/share/hermes-agent/skills ${hermesHome}/skills
        ${replayMemoryPending}
      '';
      # lockedConfig (./locked-config.nix): root's immutable config.yaml,
      # .env and the rest of what hermes reads are in place, and the unit
      # has no credentials; the owner only makes its own state directories.
      lockedPreStart = ''
        ${reapStrayGateway}
        umask 0077
        mkdir -p ${hermesHome}/cron ${hermesHome}/sessions ${hermesHome}/logs \
          ${hermesHome}/memories ${workspace}
        ${pruneMovedBundledSkills} ${ac.hermesPackage}/share/hermes-agent/skills ${hermesHome}/skills
        ${replayMemoryPending}
      '';
      openShimCaseArm = ''
          ${user})
            ${lib.concatStringsSep "\n    " (
              lib.mapAttrsToList (n: v: "export ${n}=${lib.escapeShellArg v}") unitEnv
            )}
            export PATH=${lib.escapeShellArg (lib.makeBinPath rt.path)}:"$PATH"
            cd ${lib.escapeShellArg workspace}
            ;;
        '';
      # lockedConfig (./locked-config.nix): the gateway unit's environment
      # and nothing of the caller's but terminal and locale variables. An
      # inherited HERMES_*, PYTHONPATH or PATH (from the agent's own shell
      # startup files, say) would otherwise move HERMES_HOME, the managed
      # scope, the plugin dirs or the interpreter's imports, or override
      # the gate keys, in a session Dave starts. Its PYTHONPATH is the
      # unit's too (claude-auth's), not the caller's.
      lockedShimCaseArm =
        let
          unit = config.systemd.services."hermes-agent-${user}".environment;
          env =
            lib.filterAttrs (
              n: v:
              v != null
              && n != "PATH"
            ) unit
            // {
              USER = user;
              LOGNAME = user;
              PATH = "${lib.makeBinPath rt.path}:/run/wrappers/bin:/run/current-system/sw/bin";
            };
        in
        ''
          ${user})
            keep=()
            for v in TERM COLORTERM TERM_PROGRAM TERM_PROGRAM_VERSION LANG LANGUAGE TZ \
              NO_COLOR COLUMNS LINES DISPLAY WAYLAND_DISPLAY SHELL \
              SSH_AUTH_SOCK SSH_CONNECTION SSH_CLIENT SSH_TTY ''${!LC_@}; do
              [ -n "''${!v+x}" ] && keep+=("$v=''${!v}")
            done
            uid=$(${pkgs.coreutils}/bin/id -u)
            cd ${lib.escapeShellArg workspace}
            ${pkgs.systemd}/bin/systemctl is-active --quiet hermes-agent-${user}.service || {
              echo "hermes: hermes-agent-${user} is not running (systemctl status hermes-agent-${user})" >&2
              exit 1
            }
            exec ${pkgs.coreutils}/bin/env -i "''${keep[@]}" \
              XDG_RUNTIME_DIR="/run/user/$uid" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" \
              ${lib.concatStringsSep " " (lib.mapAttrsToList (n: v: lib.escapeShellArg "${n}=${toString v}") env)} \
              ${ac.hermesPackage}/bin/hermes "$@"
            ;;
        '';
    in
    {
      inherit unitEnv;
      inherit (rt) path;
      # The parent is root's, 0711, so the owner's units can traverse it
      # and no other uid can list it.
      tmpfiles = [
        "d ${hlib.baseDir user} 0711 root root - -"
        "d ${stateDir} 0700 ${user} users - -"
        "d ${hlib.hermesDir user} 0755 ${user} users - -"
        "d ${workspace} 0755 ${user} users - -"
      ]
      # Agent-written bulk under HERMES_HOME (the system disk, outside the
      # owner's quotas): hermes' task scratch and browser screenshots,
      # its profiles' too, go after 14 unused days (systemd-tmpfiles-clean,
      # daily). `e` only ages existing directories; tmpfiles refuses to
      # follow an owner's symlink out of them (unsafe path transition).
      ++ map (p: "e ${hermesHome}/${p} - - - 14d") [
        "cache/scratch"
        "browser_screenshots"
        "profiles/*/cache/scratch"
        "profiles/*/browser_screenshots"
      ];

      # Hermes' terminal tool runs every command in one snapshot of
      # `bash -l`. On NixOS /etc/profile rebuilds PATH, so the unit's
      # PATH does not reach that shell. Export it again for the owner's
      # login shells only. The uid is
      # runtime-allocated, so the guard compares it at shell start.
      # The bare hermes package stays out: an ssh login must reach the
      # `hermes` shim, which sets HERMES_HOME.
      loginInit = ''
        if [ "$(${pkgs.coreutils}/bin/id -u)" = "$(${pkgs.coreutils}/bin/id -u ${user} 2>/dev/null)" ]; then
          export PATH="${lib.makeBinPath (lib.remove ac.hermesPackage rt.path)}:$PATH"
        fi
      '';

      # The CLI runs the agent package with the environment and PATH of
      # the gateway unit: same HERMES_HOME, venv first on PATH, skill
      # CLIs, HOME and per-setting locks. HOME is the account home, so the
      # shim enters the workspace by path.
      shimCaseArm = if locked then lockedShimCaseArm else openShimCaseArm;

      services = venv.services // {
        # Root's copies of the Nix skill roots config.yaml names
        # (syncSkills above). Its ExecStart names the list of store paths,
        # so a skill edit changes this unit alone and the switch reruns
        # it; the gateway and the dashboard only Want it and start after
        # it, so its restart never reaches them (no Requires/PartOf), and
        # neither unit's text holds a skill's store path. A failed copy
        # leaves the previous one in place and the agent running.
        "hermes-skills-${user}" = {
          description = "Nix skill roots of ${user}, copied where config.yaml names them";
          wantedBy = [ "multi-user.target" ];
          before = [
            "hermes-agent-${user}.service"
            "hermes-dashboard-${user}.service"
          ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = "${syncSkills} ${hlib.skillsDir user} ${skillList}";
            # Sees the store and its own directory, nothing else: a skill
            # that got past the symlink check still finds no secret, home
            # or agent state to copy.
            # systemd creates it (root 0755) before the namespace below.
            StateDirectory = lib.removePrefix "/var/lib/" hlib.skillsRoot;
            StateDirectoryMode = "0755";
            TemporaryFileSystem = "/:ro";
            BindReadOnlyPaths = [ builtins.storeDir ];
            BindPaths = [ hlib.skillsRoot ];
            PrivateTmp = true;
            PrivateNetwork = true;
            PrivateDevices = true;
            NoNewPrivileges = true;
            CapabilityBoundingSet = [
              "CAP_CHOWN"
              "CAP_FOWNER"
              "CAP_DAC_OVERRIDE"
            ];
          };
        };
      }
      // lib.optionalAttrs watchProfiles profileWatch.services
      // {
        "hermes-agent-${user}" = {
          description = "Hermes Agent gateway for ${user}";
          wantedBy = [ "multi-user.target" ];
          after = [
            "network-online.target"
            "hermes-firewall.service"
            "${venv.unitName}.service"
            "hermes-skills-${user}.service"
            # Commands and background jobs run in scopes of the owner's
            # user manager. Started before the gateway (the dashboard
            # looks for the user bus once, at its start) and, the point,
            # stopped after it: unordered, a shutdown of the host or the
            # container stopped both at once. The manager killed the
            # running commands before hermes knew of the stop, so a turn
            # read "terminated by signal 15" as the command's own result,
            # went on and got "Failed to connect to user scope bus" for
            # the next one, instead of being continued after the boot.
            userManager
          ];
          # Wants, never Requires or PartOf: rerunning hermes-skills-<agent>
          # after a skill edit must not restart the gateway.
          wants = [
            "network-online.target"
            "${venv.unitName}.service"
            "hermes-skills-${user}.service"
          ]
          # A paused agent's manager stays down (./paused.nix).
          ++ lib.optional (!ucfg.paused) userManager;
          unitConfig = {
            RequiresMountsFor = mounts;
            # What this catches is the attach loop: a gateway that exits
            # 75 right after every start because another gateway holds the
            # home, before hermes' own backoff runs (som, stefan, 2026-11:
            # every ~6 s for three days). After
            # 50 starts in 10 min the unit stays failed, which the fleet's
            # failed-unit alert reports; systemd's default (5 in 10 s)
            # never trips with RestartSec=5. A real crash loop stays under
            # it: hermes' own respawn-storm backoff (gateway-starts.log)
            # sleeps before the 6th start in 2 min. A /restart (SIGUSR1,
            # exit 75) does not come near it either. Once tripped, after
            # fixing the cause:
            #   systemctl reset-failed hermes-agent-<user> && systemctl start hermes-agent-<user>
            StartLimitIntervalSec = 600;
            StartLimitBurst = 50;
          };
          environment = unitEnv;
          path = rt.path;
          # Restarted after the switch's daemon-reload, never stopped
          # before it. Stopped first (the default), the unit sat stopped
          # while systemd still had its OLD definition loaded, and
          # anything that started it in that window started the old
          # package: a connection to the on-demand dashboard's forward
          # (Upholds= the dashboard, which Wants= this unit) did, and
          # the switch's later start was a no-op on a running unit. A
          # still-queued stop was even replaced by that start, so the
          # gateway never stopped at all (som, the 1.0 switch: 5 agents
          # left on the old runtime). Same for the dashboard below.
          # ./runtime-check.nix reports any process still on another
          # package. Note: the old process is stopped with the NEW unit's
          # KillMode/TimeoutStopSec, so a change to those applies to the
          # process being replaced during that switch already.
          stopIfChanged = false;
          # The profiles last, after every feature's block (camofox's is
          # mkAfter); bounded like the memory replay, so a process of the
          # agent holding the lock on profiles/ can't stall the start.
          preStart = lib.mkMerge (
            [ (if locked then lockedPreStart else agentPreStart) ]
            ++ lib.optional (!locked) (
              lib.mkOrder 2000 ''
                ${pkgs.coreutils}/bin/timeout 30s ${syncProfiles} \
                  || echo "hermes: updating the profiles' .env failed or timed out; starting anyway" >&2
              ''
            )
          );
          serviceConfig = {
            User = user;
            Group = "users";
            WorkingDirectory = workspace;
            LoadCredential = lib.optionals (!locked) (
              lib.mapAttrsToList (name: path: "${name}:${path}") ucfg.secretEnv
            );
            ExecStart = "${withSession} ${ac.hermesPackage}/bin/hermes gateway";
            # Covers the preStart. Warm it takes 2-8 s (several named
            # profiles at the top), but a deploy that restarts every agent
            # at once makes each start ~10x slower (som, 2026-11: a 2 s
            # preStart took 20 s, a 7 s one hit systemd's default 90 s and
            # failed the switch). Its slow steps are bounded on their own
            # (stray gateways 30 s + kill, memory replay 30 s, profile sync
            # 30 s); the rest is a few bash steps and one config merge.
            # 10 min is far above that worst case, so a busy host never
            # fails a deploy, while a start that really hangs still ends.
            TimeoutStartSec = "10min";
            # `hermes gateway restart` SIGUSR1s this main process
            # (patches/hermes-gateway-restart-foreign-unit.patch). The
            # gateway drains and exits 75 (gateway/restart.py,
            # GATEWAY_SERVICE_RESTART_EXIT_CODE); `always` relaunches it.
            Restart = "always";
            RestartSec = 5;
            # A stop lets running chat turns finish for up to
            # agent.restart_drain_timeout (90 s, ./options.nix); hermes'
            # own shutdown watchdog ends the process at drain + 60 s
            # (gateway/shutdown_watchdog.py), so systemd's SIGKILL comes
            # only after that. A turn still running at the drain's end
            # continues after the restart (restart_auto_continue).
            # A system shutdown caps all of that to shutdownStopBudget
            # (options.nix): ExecStop below writes the marker the gateway
            # reads on SIGTERM.
            TimeoutStopSec = 180;
            UMask = "0007";
            BindPaths = userTmpBinds;
          }
          // shutdownStop
          // oomProtect
          // memoryLowOf cfg.memoryLow
          // residentOf ucfg.residentMemory
          // hardening;
        };

        # Web dashboard, a separate process upstream; it shares state
        # through HERMES_HOME. It binds its backend on loopback; the
        # root-held port (forwards.nix) bridges to it. Whether it asks for
        # a login is the managed environment's business (a public
        # deployment turns hermes' OIDC gate on through it).
        # On demand (options.nix, dashboardIdleExit): not started at boot
        # but by the first connection to its root-held port
        # (./forwards.nix), a hermes-notify message (./agent-notify.nix)
        # or, at boot, work its last run left (hermes-dashboard-pending
        # below); once idle it exits by itself with status 80 (the
        # patch's IDLE_EXIT_STATUS), a success not to restart on. Every
        # other end, a clean one included, restarts it as before: a turn
        # its drain interrupted resumes at once, not on the next
        # connection.
        "hermes-dashboard-${user}" = {
          description = "Hermes Agent web dashboard for ${user}";
          wantedBy = lib.optional (!onDemand) "multi-user.target";
          # The dashboard reads the .env the agent's preStart refreshes.
          # Wants, not Requires: an agent restart must not take the
          # dashboard down.
          after = [
            "network-online.target"
            "hermes-firewall.service"
            "${venv.unitName}.service"
            "hermes-skills-${user}.service"
            "hermes-agent-${user}.service"
            # as the gateway's above
            userManager
          ];
          wants = [
            "network-online.target"
            "hermes-skills-${user}.service"
            "hermes-agent-${user}.service"
          ]
          ++ lib.optional (!ucfg.paused) userManager;
          unitConfig.RequiresMountsFor = mounts;
          environment = unitEnv;
          path = rt.path;
          # Restarted after the switch's daemon-reload (the gateway's
          # stopIfChanged above): stopped before it, its forward's next
          # connection started it again from the old definition.
          stopIfChanged = false;
          # The agent may have written keys the dashboard must not see
          # since the agent's preStart ran (options.nix, dashboardDropEnv);
          # killing the dashboard restarts it through here. Both files
          # hermes reads keys from (hermes_cli/env_loader.py): .env, and
          # .op.env, the 1Password bootstrap it loads after .env without
          # override, so a key missing from .env would come from there.
          # A locked agent's are root's (./locked-config.nix): nothing to
          # drop.
          preStart = lib.optionalString (!locked) (
            lib.concatMapStrings
              (file: ''
                ${dropEnvKeys} ${hermesHome}/${file} ${
                  lib.escapeShellArg (
                    lib.concatMapStringsSep "|" (k: "(?:${k})") ([ "HERMES_MANAGED(_DIR)?" ] ++ ucfg.dashboardDropEnv)
                  )
                }
              '')
              [
                ".env"
                ".op.env"
              ]
          );
          script = ''
            exec ${withSession} ${ac.hermesPackage}/bin/hermes dashboard \
              --no-open --host 127.0.0.1 \
              --port $((${toString hlib.dashboardBackendBase} + $(id -u)))
          '';
          serviceConfig = {
            User = user;
            Group = "users";
            WorkingDirectory = workspace;
            Restart = "always";
            RestartSec = 5;
          }
          // lib.optionalAttrs onDemand {
            # The idle exit (above).
            SuccessExitStatus = 80;
            RestartPreventExitStatus = 80;
          }
          // {
            UMask = "0007";
            BindPaths = userTmpBinds;
            # A stop drains: SIGTERM goes to the dashboard alone, which
            # lets a running tool call finish (dashboard.shutdown_drain_
            # seconds, ./options.nix), keeps the restart markers of the
            # turns it then interrupts, and the next start continues them
            # (patches/hermes-dashboard-resume-after-restart.patch). With
            # control-group the TERM reached the tool's command at once.
            # What is left in the cgroup once the dashboard exited gets
            # SIGKILL. Background processes the agent started (terminal
            # background=true) are not in it: each runs in a user scope of
            # its own and the next start re-adopts it
            # (terminal.background_restart_safe, ./options.nix,
            # patches/hermes-restart-durability-v1.patch); only
            # PTY ones still die here, and are reported as killed. Not
            # KillMode=process: that would leave every tool child of the
            # old process running unsupervised.
            KillMode = "mixed";
            # Above the drain (60s) plus the exit flush (5s) and teardown.
            # A system shutdown caps the drain to shutdownStopBudget - 8 s.
            TimeoutStopSec = 120;
          }
          // shutdownStop
          // oomProtect
          // hardening;
        };
      }
      // lib.optionalAttrs (onDemand && cfg.forwards.dashboard.enabledFor user) {
        # At boot, an on-demand dashboard starts only when its last run
        # left work the next start finishes by itself (./dashboard-pending.py:
        # an interrupted turn, a background job, a subagent or its result).
        # The check runs as the agent; only the start is root's.
        "hermes-dashboard-pending-${user}" = {
          description = "Start the dashboard of ${user} at boot if work is pending";
          wantedBy = [ "multi-user.target" ];
          after = [ "hermes-agent-${user}.service" ];
          unitConfig.RequiresMountsFor = mounts;
          # At boot (and the switch that first adds it); a later change
          # does not run it again.
          restartIfChanged = false;
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            User = user;
            Group = "users";
            ExecCondition = "${pkgs.python3}/bin/python3 -P ${./dashboard-pending.py} ${hermesHome}";
            ExecStart = "+${config.systemd.package}/bin/systemctl start --no-block hermes-dashboard-${user}.service";
          }
          // cfg.backendBindRules user;
        };
      };

      paths = lib.optionalAttrs watchProfiles profileWatch.paths;
      timers = lib.optionalAttrs watchProfiles profileWatch.timers;

      # The units hand their tools the owner's session bus and runtime dir
      # (withSession), so a tool can start a process under the owner's
      # lingering user manager (`systemd-run --user`), which is no child
      # of theirs. The manager gets the same set, and with it everything
      # it starts. A drop-in file of its own on the upstream template's
      # instance: a services entry would also set the manager's PATH, and
      # a systemd.units one would be the instance's only overrides.conf,
      # which other modules write too (mullvad-egress). A switch never
      # restarts user@ units, so a running manager picks it up on its next
      # start.
      userManagerDropin =
        pkgs.writeTextDir "etc/systemd/system/user@${toString ucfg.uid}.service.d/hyperhermes-hardening.conf"
          ''
            [Service]
            ${utils.systemdUtils.lib.attrsToSection cfg.hardening.serviceConfig}'';
    };
  users = lib.mapAttrs perUser cfg.agents;
  # Static top-level option keys only. A config-dependent mkMerge list at
  # the config root would make option-key resolution depend on cfg.agents,
  # and that is infinite recursion.
  forEachUser = f: lib.mkMerge (lib.mapAttrsToList (user: _: f users.${user}) cfg.agents);
  anyUser = cfg.agents != { };

  hermesShim = pkgs.writeShellScriptBin "hermes" ''
    u="$(${pkgs.coreutils}/bin/id -un)"
    case "$u" in
    ${lib.concatMapStrings (u: u.shimCaseArm) (lib.attrValues users)}
    *)
      echo "hermes: no hermes agent configured for user $u" >&2
      exit 1
      ;;
    esac
    ${pkgs.systemd}/bin/systemctl is-active --quiet "hermes-agent-$u.service" || {
      echo "hermes: hermes-agent-$u is not running (systemctl status hermes-agent-$u)" >&2
      exit 1
    }
    exec ${ac.hermesPackage}/bin/hermes "$@"
  '';
in
{
  config = lib.mkIf anyUser {
    systemd.services = forEachUser (u: u.services);
    systemd.paths = forEachUser (u: u.paths);
    systemd.timers = forEachUser (u: u.timers);
    systemd.tmpfiles.rules = [
      "d ${hlib.stateRoot} 0755 root root - -"
    ]
    ++ lib.concatMap (u: u.tmpfiles) (lib.attrValues users);
    systemd.packages = lib.optionals cfg.hardening.enable (
      map (u: u.userManagerDropin) (lib.attrValues users)
    );
    environment.systemPackages = [ hermesShim ];
    # agents.<name>.extraPackages, by the path the units' PATH names
    # (./agent-config.nix, agentTools).
    environment.etc =
      lib.mapAttrs' (
        user: ucfg: lib.nameValuePair (ac.agentToolsEtc user) { source = ac.agentTools user ucfg; }
      ) (lib.filterAttrs (_: a: a.extraPackages != [ ]) cfg.agents)
      # HERMES_* of the units, for a hermes in a job of agent-run
      # (./long-jobs/agent-run.py), and the PATH of today for one planned
      # long ago; names and paths, no secrets.
      // lib.mapAttrs' (
        user: u:
        lib.nameValuePair "hyperhermes/agent-env/${user}.json" {
          text = builtins.toJSON (
            lib.mapAttrs (_: toString) (lib.filterAttrs (n: v: v != null && lib.hasPrefix "HERMES_" n) u.unitEnv)
            // {
              PATH = lib.makeBinPath (lib.remove ac.hermesPackage u.path);
            }
          );
        }
      ) users;
    environment.extraInit = lib.concatMapStrings (u: u.loginInit) (lib.attrValues users);
    # The venv's manylinux wheels dlopen host libraries; nix-ld serves the
    # standalone executables pip installs.
    programs.nix-ld.enable = true;
    programs.nix-ld.libraries = pythonVenv.nixLdLibraries;
  };
}
