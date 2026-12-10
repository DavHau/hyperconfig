# The recurring-task SLO checks as PromQL, shared by the Grafana rules
# (../monitoring-alerts.nix) and the VM test (./test.nix), so the test
# runs the expressions that alert. Each returns only breaching series
# (value > 0), labelled instance, task and `why`.
{ lib }:
let
  by = "max by (instance, task)";
  slo = kind: "${by} (recurring_task_slo_seconds{kind=\"${kind}\"})";
  why = w: e: ''label_replace(${e}, "why", "${w}", "", "")'';
in
{
  # Seconds past the limit, or the limit itself when nothing is on record.
  stale = lib.concatStringsSep " or " [
    (why "late: no successful run within its SLO" "((time() - ${by} (recurring_task_last_success_seconds)) - on (instance, task) ${slo "run"}) > 0")
    (why "no successful run on record" "${slo "run"} unless on (instance, task) recurring_task_last_success_seconds")
    (why "result older than its SLO" "(${by} (recurring_task_result_age_seconds) - on (instance, task) ${slo "result"}) > 0")
    (why "result not measured (probe failing)" "${slo "result"} unless on (instance, task) recurring_task_result_age_seconds")
  ];

  # Hermes work a restart interrupted and nothing resumed, in the last 24 h
  # (./recurring_tasks.py resume_misses), per agent, profile and kind.
  resumeMissed = "max by (instance, agent, profile, kind) (hermes_resume_missed_recent) > 0";
  # An agent whose resume state the exporter could not read (blind: a miss would go unseen).
  resumeBlind = "max by (instance, agent) (hermes_resume_read_ok) == 0";
  # afk sessions a guest user's herdr holds that no process runs 10 min after
  # its server started (../herdr-omp-resume: a restart stopped them, none resumed)
  afkResumeMissed = "max by (instance, machine, user) (afk_resume_missed) > 0";
  afkResumeBlind = "max by (instance, machine, user) (afk_resume_read_ok) == 0";

  # The exporter itself: its timestamp stops moving when its timer dies
  # (Alloy keeps re-reading the last file) or the file is gone. Seconds
  # of silence, per host; only for a host that has reported within 30
  # days, so a host in the registry that is not deployed yet stays quiet.
  exporterSilent =
    hosts:
    lib.concatMapStringsSep " or " (
      host:
      ''(time() - max by (instance) (last_over_time(recurring_tasks_exporter_last_run_seconds{instance="${host}"}[30d]))) > 3600''
    ) hosts;
}
