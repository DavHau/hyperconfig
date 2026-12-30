# T3 Code, the GUI control plane for coding agents, with oh-my-pi as a
# ready provider, on Dave's desktop (amy); package ../../pkgs/t3code
# (github:pingdotgg/t3code). Dave starts "T3 Code (Beta)" from the launcher
# (`t3code-desktop`); the app runs its own server on loopback as him and
# drives the harness CLIs on PATH with his own logins (afk/omp here).
#
# omp: T3 speaks ACP (Agent Client Protocol) to local agent commands, and
# `afk --mode acp` is omp's complete ACP agent. T3CODE_OMP_COMMAND makes the
# server add an "oh-my-pi" provider running `afk --mode acp` once
# (pkgs/t3code/omp-packaged-instance.patch); Dave's later edits in
# Settings -> Providers stay. afk, not bare omp: afk is the omp
# distribution Dave uses (its profile ~/.omp/profiles/afk: models, rules,
# skills, TeamClaude). A bare `omp` instance can be added in Settings ->
# Providers -> Add provider -> Show more -> Local ACP command (`omp`,
# arguments `--mode` and `acp`).
#
# /etc/t3code/policy.json (T3's managed policy, read at server start):
# no usage telemetry, and no self-update (`t3 update` would install an
# unpatched upstream build under ~/.t3 that shadows this one). Remote
# access (LAN pairing, T3 Connect) stays Dave's choice in the app; since
# 0.1.18 a server linked to Connect also listens on private LAN and
# Tailscale addresses (limits.connect = false would forbid it), and T3's
# MCP gateway is on by default (limits.mcpGateway = false).
{ config, lib, pkgs, inputs, ... }:
let
  system = pkgs.stdenv.hostPlatform.system;
  t3code = pkgs.callPackage ../../pkgs/t3code {
    llmAgents = inputs.llm-agents.packages.${system};
  };
in
{
  environment.systemPackages = [
    t3code # `t3`: CLI and headless server (`t3 serve`, `t3 thread ...`)
    t3code.desktop # `t3code-desktop` + its launcher entry
  ];

  # Session-wide so both the launcher-started app and `t3` in a shell
  # see it (the desktop app hands its environment to its server).
  environment.sessionVariables.T3CODE_OMP_COMMAND = "/run/current-system/sw/bin/afk";

  environment.etc."t3code/policy.json".text = builtins.toJSON {
    schemaVersion = 1;
    organization = "hyperconfig";
    limits = {
      telemetry = false;
      updates.mode = "off";
    };
  };
}
