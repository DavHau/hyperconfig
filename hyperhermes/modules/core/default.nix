# Hermes agents (NousResearch hermes-agent) running natively on the host
# (`services.hyperhermes.agents`): per agent, the gateway and the web
# dashboard run as that agent's own login account. Core is on as soon as
# one agent is declared.
#
# Per-agent separation, every piece of which must survive a change here:
#   - state in /var/lib/hermes/<agent>/state, 0700 the owner, inside a root
#     0711 directory (agents.nix),
#   - secrets as systemd credentials of hermes-agent-<agent>, rewritten
#     into the owner's .env, and with the other hermes-native blocks into
#     each named profile's .env (hermes reads only a profile's own); never
#     in the store (agent-config.nix, profile-env.py),
#   - a per-agent managed config dir (HERMES_MANAGED_DIR) pinning exactly
#     the Nix keys (agents.nix),
#   - root-held dashboard ports (and those features add), bridged per
#     connection to the owner's backends by an owner-uid-checking forward
#     (forwards.nix),
#   - owner-only iptables gates on those ports and their backends
#     (firewall.nix),
#   - lockedConfig: what hermes reads as its configuration root's and
#     Nix-generated, out of the agent's reach (locked-config.nix),
#   - the vault (saved logins, cards) in a broker the agent's uid cannot
#     read; values only to its gateway and dashboard processes for a fill
#     (vault-broker.nix),
#   - messages from another agent into a chat session only from root, framed
#     as never the owner's (agent-notify.nix).
#
# Every agent also gets the getting-software skill and the nix setup it
# relies on (software.nix): software without root. Its own failing user
# units and programs the store cleanup will take reach it as a message
# (upkeep.nix). Its long jobs survive a restart, or say that they did not
# (long-jobs.nix).
#
# A switch restarts every agent onto the new package; runtime-check.nix
# reports a process left on another one.
#
# `hermes-agent` is this flake's input: the package source and its
# config merge script.
{ hermes-agent }:
let
  # lib.modules.importApply, without needing lib to build `imports`. The
  # key lets the module system drop a second import of core (default plus
  # core, or two features each importing it).
  importApply = file: arg: {
    _file = file;
    key = toString file;
    imports = [ (import file arg) ];
  };
in
{
  imports = [
    (importApply ./options.nix { inherit hermes-agent; })
    ./accounts.nix
    (importApply ./agents.nix { inherit hermes-agent; })
    ./forwards.nix
    ./firewall.nix
    ./locked-config.nix
    ./vault-broker.nix
    ./remotes.nix
    ./agent-notify.nix
    ./paused.nix
    ./runtime-check.nix
    ./software.nix
    ./upkeep.nix
    ./long-jobs.nix
    ./tool-sandbox.nix
    ./cron-jobs.nix
  ];
}
