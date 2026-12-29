# The fleet's recurring tasks, as data: what must keep happening, where,
# and how fresh it must stay. ./default.nix exports each task's freshness
# on its host; ../monitoring-alerts.nix alerts on a breach (./promql.nix);
# the morning brief lists the stale ones (../infra-space/decisions.nix).
#
# Per task (attribute name = the task's label):
#   host       machine whose exporter reports it (its networking.hostName)
#   unit       systemd unit whose successful runs count; null = no run SLO
#   container  the unit runs in this nspawn guest of `host` (read from the
#              host with systemctl/journalctl -M: the guest needs no exporter)
#   runSlo     max seconds since the unit's last successful run
#   result     what the task achieves, when measurable:
#                command  bash printing the unix time the current result
#                         was made; runs unprivileged on `host`, with network
#                slo      max age in seconds
#                what     one line for the brief
#   repair     skill that repairs it (step 7 of the design starts it);
#              null = a session repairs it by hand
#   owner      who looks when it is stale
#
# Hours/days below are plain arithmetic: 26 h = a daily job with 2 h slack.
let
  h = n: n * 3600;
  d = n: n * 86400;
  # main's flake.lock as GitHub serves it now (the repo is public), not a
  # local checkout that may lag.
  mainLock = "curl -fsS --max-time 60 https://raw.githubusercontent.com/DavHau/hyperconfig/main/flake.lock";
  # The node the flake's own input points at (root's inputs), not the
  # node named after it: a dependency's nixpkgs may hold that name
  # (afk's nixos-unstable tarball did, main's own was nixpkgs_5).
  lockAge = input: "${mainLock} | jq -er '.nodes[.nodes[.root].inputs.\"${input}\"].locked.lastModified'";
  # When main's nixpkgs fell behind its channel: the push that moved the
  # channel off main's commit (GitHub's push log of the branch), or now while
  # main has the channel's head. Not the commit's own age: the channel can
  # stall (2026-12-17 to 12-25: no push, the nightly bump healthy with
  # nothing to take). A stalled channel is no fault of the bump's, but it is
  # an alarm of its own: patch-watch's, after 72 h (../infra-space/patch-watch.nix).
  # The commit's age still counts when the push log is unreadable or lacks
  # the commit.
  nixpkgsBehindSince = ''
    node=$(${mainLock} | jq -ec '.nodes[.nodes[.root].inputs.nixpkgs]')
    made=$(printf '%s' "$node" | jq -er .locked.lastModified)
    rev=$(printf '%s' "$node" | jq -er .locked.rev)
    ref=$(printf '%s' "$node" | jq -er .original.ref)
    since=$(curl -fsS --max-time 30 "https://api.github.com/repos/NixOS/nixpkgs/activity?ref=refs/heads/$ref&per_page=100" |
      jq -er --argjson made "$made" --arg rev "$rev" '
        if .[0].after == $rev then now | floor
        else [.[] | select(.before == $rev) | .timestamp | fromdate][0] // $made
        end') || since=$made
    echo "$since"'';
  infraSpace = {
    host = "som";
    container = "infra-space";
    owner = "infra";
  };
in
{
  decisions-curate = infraSpace // {
    unit = "decisions-curate.service";
    runSlo = h 26;
  };

  decisions-brief = infraSpace // {
    unit = "decisions-brief.service";
    runSlo = h 26;
  };

  # The nightly agent run (../infra-space/nixpkgs-bump.nix) and what it is
  # for: main's nixpkgs no more than a week behind its channel.
  nixpkgs-bump = infraSpace // {
    unit = "nixpkgs-bump.service";
    # A run may take up to its 16 h timeout (2026-12-11 01:32 to
    # 2026-12-12 04:19 = 26.8 h between successes, both healthy): a day plus
    # that timeout, plus up to 4 h waiting for the inputs bump, plus the
    # timer's 15 min jitter.
    runSlo = h 24 + h 16 + h 4 + h 1;
    result = {
      command = nixpkgsBehindSince;
      slo = d 7;
      what = "main's nixpkgs";
    };
    repair = "nixpkgs-bump";
  };

  # The weekly bump of every other input and followed pin
  # (../infra-space/inputs-bump.nix), and what it is for: main's inputs
  # current. home-manager moves upstream every few days, so its age is
  # how long ago a run last landed (or how long it has been held back).
  inputs-bump = infraSpace // {
    unit = "inputs-bump.service";
    # A week, plus its 21 h timeout, plus 1 h for the timer's jitter (not
    # for a start delayed by the nixpkgs bump or cve-watch).
    runSlo = d 7 + h 21 + h 1;
    result = {
      command = lockAge "home-manager";
      slo = d 21;
      what = "main's home-manager (the inputs bump's)";
    };
    repair = "inputs-bump";
  };

  # The nightly deploy (../infra-space/auto-deploy.nix).
  auto-deploy = infraSpace // {
    unit = "auto-deploy.service";
    # Due 04:30, waits for the bump and cve-watch until 06:00 at the latest,
    # then runs for up to 8 h: a day plus that.
    runSlo = h 24 + h 10;
  };

  # The security nights (../infra-space/security-jobs.nix): daily CVE
  # watch, weekly hygiene report and security audit.
  cve-watch = infraSpace // {
    unit = "cve-watch.service";
    # Its 02:30 start waits up to 4 h for the 01:30 bump (2026-12-16: the
    # bump ran 01:43-05:43) and up to 4 h for the other security jobs, then
    # its own run may take 12 h: a day plus that, plus 2 h of margin.
    runSlo = h 24 + h 20 + h 2;
  };
  # The half-hourly kernel check of every host (../infra-space/patch-watch.nix);
  # past 2 h without a check Grafana pages by itself.
  patch-watch = infraSpace // {
    unit = "patch-watch.service";
    runSlo = h 3;
  };
  hygiene-report = infraSpace // {
    unit = "hygiene-report.service";
    # its waits for other jobs and for the shared lock (4 h each), its own
    # run (up to 12 h), 2 h of margin
    runSlo = d 7 + h 22;
  };
  security-audit = infraSpace // {
    unit = "security-audit.service";
    # its waits for other jobs and for the shared lock (4 h each), its own
    # run (up to 12 h), 2 h of margin
    runSlo = d 7 + h 22;
  };

  # The weekly reviews (../infra-space/review-jobs.nix): process review,
  # tool health, build performance.
  process-review = infraSpace // {
    unit = "process-review.service";
    # its waits for other jobs and for the shared lock (4 h each), its own
    # run (up to 12 h), 2 h of margin
    runSlo = d 7 + h 22;
  };
  tool-health = infraSpace // {
    unit = "tool-health.service";
    # its waits for other jobs and for the shared lock (4 h each), its own
    # run (up to 12 h), 2 h of margin
    runSlo = d 7 + h 22;
  };
  build-perf = infraSpace // {
    unit = "build-perf.service";
    # its waits for other jobs and for the shared lock (4 h each), its own
    # run (up to 12 h), 2 h of margin
    runSlo = d 7 + h 22;
  };

  # The daily repair sweep of failed jobs (../infra-space/job-doctor.nix);
  # job-doctor-scan never reports its failure (no loops): the brief does.
  job-doctor = infraSpace // {
    unit = "job-doctor.service";
    runSlo = h 26;
  };

  # Moved to upstream master's tip by every nightly bump.
  searxng-pin = infraSpace // {
    result = {
      command = lockAge "searxng";
      slo = d 14;
      what = "main's searxng pin";
    };
    repair = "nixpkgs-bump";
  };

  # Saturday's bump also builds cm-pi and roots it on som
  # (../infra-space/gcroots.nix): the rooted system's nixpkgs date (its
  # name ends in <release>.<YYYYMMDD>.<rev>) is how far cm-pi's
  # deployable build lags; a week's cadence plus the week main may lag.
  cm-pi-build = infraSpace // {
    result = {
      command = ''
        sys=$(readlink /nix/var/nix/gcroots/infra-space/cm-pi/current)
        day=$(printf '%s\n' "$sys" | sed -nE 's/.*-nixos-system-cm-pi-[0-9.]+\.([0-9]{8})\.[0-9a-f]+$/\1/p')
        test -n "$day"
        date -u -d "$day" +%s'';
      slo = d 14;
      what = "cm-pi's rooted system's nixpkgs";
    };
    repair = "nixpkgs-bump";
  };

  # som's agents to nas (../hermes-agents-backup).
  hermes-backup = {
    host = "som";
    unit = "borgbackup-job-nas.service";
    runSlo = h 26;
    owner = "infra";
  };

  # som's daily removal of vault films nobody plays (../webtor/vault-gc.nix).
  webtor-vault-gc = {
    host = "som";
    unit = "webtor-vault-gc.service";
    runSlo = h 26;
    owner = "infra";
  };

  # edi's and bam's service data to nas (../postgres-dumps, ../backup-dumps.nix).
  edi-backup = {
    host = "edi";
    unit = "borgbackup-job-nas.service";
    runSlo = h 26;
    owner = "infra";
  };
  bam-backup = {
    host = "bam";
    unit = "borgbackup-job-nas.service";
    runSlo = h 26;
    owner = "infra";
  };

  # bam's daily pull into /vault/parquet (../storagebox-sync.nix).
  storagebox-sync = {
    host = "bam";
    unit = "storagebox-sync.service";
    runSlo = h 26;
    owner = "infra";
  };
}
