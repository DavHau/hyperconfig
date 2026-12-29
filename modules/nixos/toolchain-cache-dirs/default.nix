/*
  Tool defaults that keep rebuildable downloads (module caches, package
  stores, model files) in ~/.cache, for hosts where ~/.cache is a
  non-snapshotted scratch dataset and ~ a small, backed-up one (entity
  storage). The variables are hyperhermes' modules/slot/vars.nix, shared
  with the hermes agents and slot guests (nixosModules.slot).

  - Login sessions: environment.sessionVariables, i.e. /etc/set-environment
    (shells, which expand $HOME) and pam_env (every PAM session, systemd
    user managers included).
  - Hermes agents: their units have no PAM session, so the same variables
    go to services.hyperhermes.homeEnvironment, which resolves $HOME per
    agent, when hyperhermes is imported.
  - ./storage-skill: the agent skill explaining the layout; the host wires
    it to its agents (it needs hyperhermes' mkAgentSkill).
*/
{
  config,
  lib,
  options,
  ...
}:
let
  cfg = config.hyper.toolchainCacheDirs;
in
{
  options.hyper.toolchainCacheDirs = {
    enable = lib.mkEnableOption "tool cache and download dirs under ~/.cache";
    variables = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = import ../../../hyperhermes/modules/slot/vars.nix;
      description = "Variables to set, values with a literal `$HOME`.";
    };
  };

  config = lib.mkIf cfg.enable (
    {
      environment.sessionVariables = cfg.variables;
    }
    # The option exists only where hyperhermes' core module is imported.
    // lib.optionalAttrs (options ? services.hyperhermes.homeEnvironment) {
      services.hyperhermes.homeEnvironment = cfg.variables;
      # The rule itself, in every agent's system prompt: a skill is read
      # only by an agent that already suspects it needs it.
      services.hyperhermes.settings.agent.environment_hint = lib.mkDefault (
        "Storage, two kinds. Permanent: your home (~), small, with a hard limit: only code, configuration, notes "
        + "and results that matter. Scratch: ~/scratch and ~/.cache (on the GPU host vit.d also ~/jobs), larger, "
        + "never backed up, deleted after 15 days without use: everything that can be rebuilt or downloaded again "
        + "(datasets, models, virtualenvs, node_modules, build trees, git worktrees, run output). Choose before you "
        + "write: big or rebuildable goes to ~/scratch/<project>/. Copy a result worth keeping to your home. "
        + "\"Disk quota exceeded\" means one of the two is full: `df -h ~ ~/scratch` shows which; clean up there. "
        + "Details: skill storage."
      );
    }
  );
}
