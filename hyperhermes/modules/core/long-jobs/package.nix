# agent-run (./agent-run.py) with its unit tests.
{
  pkgs,
  systemd,
  # ../long-jobs.nix, longJobs.memory
  max ? "24G",
  swapMax ? "4G",
  most ? null,
}:
pkgs.runCommand "agent-run"
  {
    nativeBuildInputs = [
      pkgs.makeWrapper
      pkgs.python3
    ];
    meta.mainProgram = "agent-run";
    passthru.memory = { inherit max swapMax; };
  }
  ''
    cp ${./agent-run.py} agent_run.py
    cp ${./agent_run_test.py} agent_run_test.py
    python3 -m unittest -v agent_run_test
    makeWrapper ${pkgs.python3}/bin/python3 $out/bin/agent-run \
      --add-flags "-I ${./agent-run.py}" \
      --set AGENT_RUN_SELF $out/bin/agent-run \
      --set AGENT_RUN_LASTING /run/current-system/sw/bin/agent-run \
      --set AGENT_RUN_MEMORY_MAX "${max}" \
      --set AGENT_RUN_SWAP_MAX "${swapMax}" \
      --set AGENT_RUN_MEMORY_MOST "${if most == null then "" else most}" \
      --set AGENT_RUN_SYSTEMCTL ${systemd}/bin/systemctl \
      --set AGENT_RUN_SYSTEMD_RUN ${systemd}/bin/systemd-run
  ''
