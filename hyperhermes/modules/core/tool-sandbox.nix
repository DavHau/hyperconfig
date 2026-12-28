# toolSandbox (services.hyperhermes.agents.<name>.toolSandbox): the
# agent's terminal and every other shell its tools start run confined
# (./tool-sandbox.c, Landlock + seccomp, unprivileged, so it works under
# core's hardening and NoNewPrivileges). For agents whose turns come
# from people other than the owner or from untrusted text (voice, group
# bots): a prompt-injected command can then neither read the agent's
# secrets nor reach what the agent's own process may.
#
# What a sandboxed shell sees:
#   - files: the Nix store and system profile (read, execute), /etc,
#     /proc and /sys (read; Landlock also refuses ptrace and
#     /proc/<pid>/{environ,mem,fd} of the gateway, which lies outside the
#     sandbox), the account home (read), its workspace, the terminal's
#     temp dir, /dev and /tmp (read-write; not the rest of the home:
#     ~/.config's user units and environment.d and ~/.ssh run unconfined
#     later), the python venv (read, execute), plus `readOnly` /
#     `readWrite`. NOT the state dir ($HERMES_HOME: .env, auth.json,
#     state.db, memories, skills, cron jobs), the systemd credentials, /run,
#     other homes;
#   - network: TCP connect only to `tcpPorts` (default DNS, HTTP, HTTPS),
#     no TCP listen; no unix sockets at all (the user manager's bus, so no
#     `systemd-run --user`, the gateway's control socket, the nix daemon:
#     no `nix shell`); the host's own guards (LAN guard, loopback gate)
#     still apply on top;
#   - environment: every secretEnv name removed (hermes' own scrub skips
#     names only an MCP server's headers use).
# Hermes runs tool commands through the first `bash` on PATH and $SHELL
# (agent-config.nix toolBash); with toolSandbox that wrapper enters the
# sandbox before the real bash. The file tools' reads and searches go
# through that shell too (HERMES_NATIVE_FILE_READ=0: hermes' in-process
# fast path would open files as the gateway), and LSP is off (its servers
# start from the gateway, unconfined, on code the agent wrote). The
# terminal's temp dir (staged commands) moves out of $HERMES_HOME into the
# home for it; background jobs' output logs stay in $HERMES_HOME/logs
# (written by the gateway; a re-adopted job after a gateway restart loses
# its exit status). hermes lints TypeScript with node from the gateway
# (unconfined) once the workspace is a git repo: the agent's own policy must
# keep it from writing .ts files (the voice agent's policy.py does). Not
# covered: execute_code (python, started by hermes
# directly: keep the code_execution toolset off for such agents) and stdio
# MCP servers.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.hyperhermes;
  hlib = import ../../lib/core.nix { inherit lib; };
  sandboxed = lib.filterAttrs (_: a: a.toolSandbox.enable) cfg.agents;
in
{
  options.services.hyperhermes.agents = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule (
        { name, config, ... }:
        {
          options.toolSandbox = {
            enable = lib.mkEnableOption "the confined tool shell (./tool-sandbox.nix)";
            readOnly = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [ ];
              description = "Extra paths the agent's shells may read (Nix skill roots, shared data).";
            };
            readWrite = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [ ];
              description = "Extra paths the agent's shells may write.";
            };
            tcpPorts = lib.mkOption {
              type = lib.types.listOf lib.types.port;
              default = [
                53
                80
                443
              ];
              description = "TCP ports the agent's shells may connect to (any address the host's guards allow).";
            };
          };
          config = lib.mkIf config.toolSandbox.enable {
            # Staged commands and background-job logs where the shell can read
            # them (hermes' default is $HERMES_HOME/cache/terminal).
            settings.terminal.temp_dir = "/home/${name}/.cache/hermes-terminal";
            settings.lsp.enabled = false;
            environment.HERMES_NATIVE_FILE_READ = "0";
            # The restart hand-over writes $HERMES_HOME/logs from the shell.
            environment.HERMES_FOREGROUND_HANDOVER = "0";
          };
        }
      )
    );
  };

  config = lib.mkIf (sandboxed != { }) {
    systemd.services = lib.mapAttrs' (
      user: a:
      let
        hermesHome = "${hlib.stateDir user}/.hermes";
        # Is the confinement in force? The unit's own tool shell (first
        # bash on its PATH, as hermes finds it) must fail to read the
        # agent's .env and to open a TCP port outside tcpPorts; otherwise
        # the unit fails (an unconfined agent is worse than none).
        check = pkgs.writeShellScript "hermes-tool-sandbox-check-${user}" ''
          set -u
          sh=$(command -v bash)
          case "$sh" in /nix/store/*-hermes-tool-bash-${user}/bin/bash) ;; *)
            echo "tool sandbox check FAILED: bash on PATH is $sh, not the sandbox wrapper" >&2; exit 1 ;;
          esac
          if ! [ -r ${lib.escapeShellArg "${hermesHome}/.env"} ]; then
            echo "tool sandbox check FAILED: ${hermesHome}/.env missing, the read test would prove nothing" >&2; exit 1
          fi
          if "$sh" -c ${lib.escapeShellArg "exec 3< ${hermesHome}/.env"} 2>/dev/null; then
            echo "tool sandbox check FAILED: the tool shell can read the agent's .env" >&2; exit 1
          fi
          # Landlock answers EPERM ("Permission denied"); an unconfined
          # shell would get "Connection refused" from the closed port
          if ! ${pkgs.coreutils}/bin/timeout 5 "$sh" -c 'exec 3<>/dev/tcp/127.0.0.1/1' 2>&1 | ${pkgs.gnugrep}/bin/grep -q 'Permission denied'; then
            echo "tool sandbox check FAILED: the tool shell may connect to TCP ports outside its list" >&2; exit 1
          fi
          echo "tool sandbox check ok"
        '';
      in
      lib.nameValuePair "hermes-agent-${user}" {
        preStart = lib.mkBefore ''
          ${pkgs.coreutils}/bin/mkdir -p /home/${user}/.cache/hermes-terminal
        '';
        serviceConfig.ExecStartPost = [ "${pkgs.coreutils}/bin/timeout 30 ${check}" ];
      }
    ) sandboxed;
  };
}
