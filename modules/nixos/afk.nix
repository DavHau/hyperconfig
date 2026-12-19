{ pkgs, inputs, lib, config, ... }:
# afk: the omp-based harness (profile + patchset) from the local ../afk flake
# checkout. Default package is the non-sandboxed variant (private Nix store);
# afk-nosand is opt-in per host. The bare `omp` and `pi` from spaces'
# agentHarnesses stay beside it as unrelated harnesses; ./omp-p0.nix gives
# bare omp the same models.yml, and every harness shares the p0 key through
# `p0-api-key` (provider-keys.nix), the TeamClaude key through
# `teamclaude-api-key` (provider-keys.nix) and the skills in
# ~/.agents/skills.
#
# afk owns its own profile bootstrap (distribution config.yml via
# $OMP_DISTRO_CONFIG, the jj/isolation rules, the superpowers/direnv
# extensions), so this wrapper only adds what afk does NOT ship:
#
# - the models.yml with the p0 provider and the TeamClaude anthropic
#   override (omp-common.nix); `OMP_TEAMCLAUDE=0 afk` starts with omp's
#   builtin anthropic provider instead (api.anthropic.com, own Claude
#   logins), see the preHook,
# - the host-specific always-apply rule (repo layout) and the top-level
#   AGENTS.md,
# - the jobs-hub extension (background-jobs widget, Ctrl+J / /bashjobs),
# - the herdr agent-state extension (herdr-omp-agent-state/).
#
# NOT deployed here, on purpose: config.yml (afk keeps it user-owned and
# writable so runtime settings persist; defaults arrive via $OMP_DISTRO_CONFIG
# below it) and afk's own extensions/rules (its preHook runs after ours, so
# deploying them here would be an overwrite race).
#
# `hyper.afk.pinnedSettings` (the infra-space container turns tools off
# with it) cannot go into afk's distro layer: afk's wrapper exports
# OMP_DISTRO_CONFIG unconditionally after our preHook and offers no hook
# to extend it. It goes in as an omp config overlay (PI_CONFIG_FILES, the
# file form of `--config`), which afk's wrapper leaves alone and omp merges
# ABOVE the user's config.yml: the user (or an agent editing its own
# config.yml) cannot switch these back on.
#
# Skills: a user's (or agent's) own skill goes in ~/.agents/skills/<name>/
# SKILL.md, the cross-harness root omp scans natively in every home. Nix
# only ever adds per-entry store symlinks there (spaces' relink unit on
# login removes only links into the store) and in the profile's skills/
# (below), so real directories next to them survive deploys and logins.
# sbox binds it read-write (./sbox.nix); spaces guests keep their whole
# home. Not `skills.customDirectories` in config.yml: omp replaces lists
# across layers, so a user list would drop afk's distro skill dirs
# (superpowers). omp ignores ~/.omp/agent/skills (bare omp's profile),
# ~/.claude/skills and ~/.pi/agent/skills under afk.
let
  common = import ./omp-common.nix { inherit pkgs inputs lib config; };
  cfg = config.hyper.afk;
  skill =
    dir:
    lib.fileset.toSource {
      root = dir;
      fileset = dir + "/SKILL.md";
    };
  pinnedSettingsFile = (pkgs.formats.yaml { }).generate "afk-pinned-settings.yml" cfg.pinnedSettings;
  # afk with our default model in its distribution config (the lowest
  # config layer, OMP_DISTRO_CONFIG): afk's wrapper points at two store
  # files (with and without superpowers); copy the package and repoint both
  # at edited copies. afk's own default stays visible in its source.
  afkPkgs = inputs.afk.packages.${pkgs.stdenv.hostPlatform.system};
  afkUpstream = afkPkgs.afk;
  afkGit = inputs.afk.inputs.nixpkgs.legacyPackages.${pkgs.stdenv.hostPlatform.system}.git;
  swapGit = lib.versionOlder afkGit.version pkgs.git.version;
  # afk's omp plus our patches (./afk-omp-patches, the header of each says
  # why), their omp unit tests run at build. afk's wrapper execs its omp by
  # store path: the copy below points it (and lib/omp) at this one.
  ompPatches = [
    ./afk-omp-patches/omp-restore-no-blind-replay.patch
    ./afk-omp-patches/omp-agent-override-session-model.patch
  ];
  # Bundled agents that run on the parent session's own model (Dave), not
  # modelRoles.smol: `*` = the session's active model (omp-agent-override-
  # session-model patch). Distro layer, so a user's config.yml still wins.
  # omp 18.20.3 bundles no `librarian`: its entry applies to a user or
  # plugin agent of that name only.
  sessionModelAgents = [
    "scout"
    "sonic"
    "librarian"
  ];
  ompPatched = afkPkgs.omp-patched.overrideAttrs (old: {
    patches = (old.patches or [ ]) ++ ompPatches;
    postBuild = (old.postBuild or "") + ''
      echo "afk-omp-patches: unit tests"
      (cd packages/coding-agent && HOME=$TMPDIR bun test --timeout 60000 test/agent-session-restore.test.ts test/turn-recovery-replay-unsafe.test.ts test/task/restore.test.ts test/task/restore-revive.test.ts test/task/restore-no-blind-replay.test.ts test/task/agent-override-session-model.test.ts)
    '';
  });
  afkWithDefaultModel =
    pkgs.runCommand "afk"
      {
        nativeBuildInputs = [ pkgs.yq-go ];
        inherit (afkUpstream) meta;
        passthru = afkUpstream.passthru or { };
        disallowedRequisites = lib.optional swapGit afkGit;
      }
      ''
        cp -a ${afkUpstream} $out
        chmod -R u+w $out
        # bin/afk is a symlink to the inner wrapper: make it a real file
        for f in $out/bin/*; do
          if [ -L "$f" ]; then cp --remove-destination "$(readlink -f "$f")" "$f"; chmod u+w "$f"; fi
        done
        found=0
        for f in $(grep -rlE 'distro-config[a-z-]*\.yml' $out/bin); do
          for orig in $(grep -oE '/nix/store/[a-z0-9]{32}-distro-config[a-z-]*\.yml' "$f" | sort -u); do
            new=$out/share/afk/$(basename "$orig" | cut -d- -f2-)
            mkdir -p $out/share/afk
            yq '.modelRoles.default = "${cfg.defaultModel}"${
              lib.concatMapStrings (a: " | .task.agentModelOverrides.${a} = \"*\"") sessionModelAgents
            }' "$orig" > "$new"
            for a in ${lib.concatStringsSep " " sessionModelAgents}; do
              [ "$(yq ".task.agentModelOverrides.$a" "$new")" = "*" ] || { echo "afk: $a override missing in $new" >&2; exit 1; }
            done
            substituteInPlace "$f" --replace-fail "$orig" "$new"
            found=$((found + 1))
          done
        done
        [ "$found" -ge 2 ] || { echo "afk: expected 2 distro configs, patched $found" >&2; exit 1; }
        # our patched omp (ompPatched) in place of afk's own
        grep -q '${afkPkgs.omp-patched}/' $out/bin/afk || { echo "afk: wrapper does not exec ${afkPkgs.omp-patched}" >&2; exit 1; }
        substituteInPlace $out/bin/afk --replace-fail '${afkPkgs.omp-patched}/' '${ompPatched}/'
        for l in $out/lib/omp/*; do
          t=$(readlink "$l")
          case "$t" in
            ${afkPkgs.omp-patched}/*) ln -sfn "${ompPatched}''${t#${afkPkgs.omp-patched}}" "$l" ;;
            *) echo "afk: unexpected lib/omp target $t" >&2; exit 1 ;;
          esac
        done
        ! grep -rq '${afkPkgs.omp-patched}' $out || { echo "afk: unpatched omp left in $out" >&2; exit 1; }
        ! find $out -lname '${afkPkgs.omp-patched}*' | grep -q . || { echo "afk: link to the unpatched omp left" >&2; exit 1; }
        # Use our git instead of the one afk's own (older) nixpkgs puts first
        # on PATH: as of 2026-12 that is 2.56.0, hit by CVE-2026-111760
        # (submodule gitfile symlink -> hooks run on `clone
        # --recurse-submodules`; fixed 2.56.1). Only while ours is newer.
        ${lib.optionalString swapGit ''
          grep -q '${afkGit}/bin' $out/bin/afk || { echo "afk: wrapper does not put ${afkGit} on PATH" >&2; exit 1; }
          substituteInPlace $out/bin/afk --replace-fail '${afkGit}/bin' '${pkgs.git}/bin'
        ''}
      '';
in
{
  # Its worktrees (~/.omp/profiles/afk/wt) age out daily.
  imports = [ ./afk-worktree-age-out ];

  options.hyper.afk.defaultModel = lib.mkOption {
    type = lib.types.str;
    default = "anthropic/claude-opus-5-5:medium";
    description = "afk's default model (omp `modelRoles.default`) in afk's distribution layer: below the user's config.yml, so /model and the user's own config still win.";
  };

  options.hyper.afk.pinnedSettings = lib.mkOption {
    type = (pkgs.formats.yaml { }).type;
    default = { };
    example = {
      web_search.enabled = false;
    };
    description = "omp settings for afk that override the user's config.yml (an omp config overlay).";
  };

  options.hyper.afk.extraSkills = lib.mkOption {
    type = lib.types.attrsOf lib.types.path;
    default = { };
    example = lib.literalExpression "{ forge-prs = ./forge-prs-skill; }";
    description = "Skill name -> directory with its SKILL.md, linked into afk's skills beside the personal ones (a space's own how-tos).";
  };

  config.environment.systemPackages = [
    (inputs.wrappers.lib.wrapPackage {
      inherit pkgs;
      package = afkWithDefaultModel;
      preHook = ''
        # afk-omp-patches: omp-restore-no-blind-replay
        # (omp-resume, ./herdr-omp-resume, reads the line above: only this afk
        # gets `--restore` for any busy session)
        config_dir="$HOME/.omp/profiles/afk/agent"
        mkdir -p "$config_dir/rules" "$config_dir/extensions" "$config_dir/skills"
        ln -sf ${common.agentsFile} "$config_dir/AGENTS.md"
        # Host-specific always-apply rule (repo layout); the nix/direnv/jj
        # rules live in afk. Rules reach the main loop AND every subagent
        # (omp forwards rules to subagents, unlike AGENTS.md).
        ln -sf ${./default-rules.md} "$config_dir/rules/default-rules.md"
        # Personal skills (see modules/nixos/skills/): symlinked per-skill so
        # user-created skills next to them survive.
        ln -sfn ${skill ./skills/external-scripts} "$config_dir/skills/external-scripts"
        ln -sfn ${skill ./skills/project-init} "$config_dir/skills/project-init"
        # jobs-hub extension: background-bash-jobs widget + Ctrl+J / /bashjobs
        # overlay; Enter prints a job's log into the chat transcript (native
        # scrollback). /jobs is taken by the builtin printout; source + tests
        # in modules/nixos/jobs-hub/.
        ln -sf ${./jobs-hub/jobs-hub.ts} "$config_dir/extensions/jobs-hub.ts"
        # herdr <-> omp agent-state bridge: reports idle/working/blocked to
        # the herdr pane it runs in; inert outside herdr (needs HERDR_ENV=1,
        # HERDR_SOCKET_PATH, HERDR_PANE_ID). Vendored verbatim from what
        # `herdr integration install omp` writes; see herdr-omp-agent-state/.
        ln -sf ${common.herdrOmpExtension} "$config_dir/extensions/herdr-omp-agent-state.ts"
      ''
      # A space's own skills (hyper.afk.extraSkills); nothing elsewhere.
      + lib.concatStrings (
        lib.mapAttrsToList (name: dir: ''
          ln -sfn ${skill dir} "$config_dir/skills/${name}"
        '') cfg.extraSkills
      )
      # After any PI_CONFIG_FILES the caller set: later overlays win.
      + lib.optionalString (cfg.pinnedSettings != { }) ''
        export PI_CONFIG_FILES="''${PI_CONFIG_FILES:+$PI_CONFIG_FILES:}${pinnedSettingsFile}"
      ''
      # TeamClaude or not, per start: omp reads models.yml once and reloads
      # it only when its mtime changes. Both files are store paths (mtime 1),
      # so relinking never makes a running session (or its subagents, which
      # share its registry) switch; each session keeps what it started with.
      + lib.optionalString common.models-needed ''
        if [ "''${OMP_TEAMCLAUDE:-1}" = 0 ]; then
          ln -sf ${common.modelsFileDirect} "$config_dir/models.yml"
          ${lib.optionalString common.teamclaude-enabled ''echo "afk: OMP_TEAMCLAUDE=0, anthropic models go to api.anthropic.com with your own login" >&2''}
        else
          ln -sf ${common.modelsFile} "$config_dir/models.yml"
        fi
      '';
    })
  ];
}
