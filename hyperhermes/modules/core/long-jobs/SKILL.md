---
name: long-jobs
description: Run a command that takes minutes to hours (build, test, download, conversion), or start one at a later time, so that it survives restarts and never ends without a result. Use instead of a bare systemd-run --user (also --on-calendar, --on-active), at, nohup or setsid.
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

## Start at a later time

    agent-run --name <topic> --at '2027-01-02 10:30' -- <command> [args]
    agent-run --name <topic> --in 3h --no-later-than 30m -- <command> [args]

Never a `systemd-run --user --on-calendar`/`--on-active` for a job: such a
timer is gone after a restart of the host or container, without a word. This
plan is kept on disk. If everything was down at its time, the job starts as
soon as it is up again.

- It starts once. `--repeat` means the same as above: again if a restart cut
  it off.
- `--at` is in your shell's time zone unless one follows (`'... +07:00'`,
  `'... Asia/Bangkok'`); the answer and `--list` show the time with its offset
  from UTC: check it.
- `--no-later-than` (a time, or a span after the planned start) if a late start
  makes no sense. The log then says `ended, not started: too late ...`.
- `agent-run --list` shows what is planned, `agent-run --cancel <topic>` drops
  it, `systemctl --user stop <topic>` ends it once it runs.
- The script, the directory and its programs must still be there then: nothing
  in a scratch directory that is cleaned up, no `/nix/store/...` path and no
  build result.
- Your own turn at a later time (a reminder, a report) is hermes' cron, if you
  have it. Its `--no-agent --script` runs a script without a model, but only
  one in its scripts directory, without arguments, and it ends it after a time
  limit (an hour by default); a single run that was missed is skipped
  unless `--catch-up on`. So commands belong here.

A service that should always run is not a job: write a unit file in
`~/.config/systemd/user` and enable it.
