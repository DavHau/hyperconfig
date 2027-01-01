---
name: long-jobs
description: Run a command that takes minutes to hours (build, test, download, conversion) so that it survives your own restarts and never ends without a result. Use instead of a bare systemd-run --user, nohup or setsid.
---

# Long jobs

    agent-run --name <topic> --repeat -- <command> [args]

runs the command as your systemd user unit `<topic>.service` and returns at
once. It goes on while your chat or gateway restarts. A restart of the host
or container ends every process; `agent-run` then writes that into the log
and, with `--repeat`, starts the command again from its beginning (at most
3 times, within 2 days).

- `--repeat` only for what may safely run twice: builds, tests, checks,
  downloads. Never for deploys, messages, payments, migrations. Without it
  the job is not started again and its log says so.
- The log is `~/.local/state/agent-run/<topic>.log` (`--log FILE` for
  another place; each new `agent-run` empties it first). It is finished when a line starts with
  `agent-run: ended` or `agent-run: cut off by a restart (`:
  `grep -E '^agent-run: (ended|cut off by a restart \()' <log>`.
  "started again" means it runs once more. If `agent-run` itself fails, the
  job never started.
- What `agent-run` should know stands before the `--`, which is required.
- A job that ended by itself in the very moment of the restart counts as cut
  off too.
- Several steps: put them into a script. A script that keeps its own status
  file starts that file anew, since a repeat begins at the first step.
- Every job has a memory limit (`agent-run --help` shows it). One that needs
  more ends alone, and its log and `--list` say `ended, oom-kill: out of
  memory: ...` with whose limit it was. First look for why it is so big:
  one `nix eval` over many attributes (`mapAttrs` over all checks or
  machines) keeps them all in memory until it ends, so loop over the names
  with one nix process each. A measured need beyond that: `--memory 20G`.
- Names of deploys and landings end in `-ship`, `-land` or `-deploy`: when
  all jobs together run out of memory, those are spared as long as others
  hold much.
- A `hermes` in the job finds your home and configuration by itself.
- `-E NAME=VALUE` sets environment (never a
  secret: it is kept in a file), `--cwd DIR` sets the directory.
- `agent-run --list` shows your jobs, `systemctl --user stop <topic>` ends
  one for good.

A service that should always run is not a job: write a unit file in
`~/.config/systemd/user` and enable it.
